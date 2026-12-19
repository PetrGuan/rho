//! Single-pass command expansion. Values copied from arguments are never scanned as templates.
// Pi coding-agent/src/core/prompt-templates.ts:25-124,323-342 (MIT, Earendil Inc.).
const std = @import("std");
const cli = @import("cli.zig");
const limits = @import("limits.zig");
const Allocator = std.mem.Allocator;
const Bytes = []const u8;

pub fn split(text: Bytes) !struct { name: Bytes, args: Bytes } {
    var it = (try std.unicode.Utf8View.init(text)).iterator();
    while (it.i < text.len) {
        const start = it.i;
        if (cli.whitespace(it.nextCodepoint().?)) return .{ .name = text[0..start], .args = text[it.i..] };
    }
    return .{ .name = text, .args = "" };
}

// Store one joined string and offsets so repeated slices never rejoin or rescan arguments.
const Args = struct {
    joined: Bytes,
    starts: []const u32,

    fn parse(a: Allocator, input: Bytes) !Args {
        try limits.check(0, input.len, limits.max.frame);
        var it = (try std.unicode.Utf8View.init(input)).iterator();
        const buf = try a.alloc(u8, input.len);
        var starts: std.ArrayList(u32) = .empty;
        var used: usize = 0;
        while (it.i < input.len) {
            const begin = it.i;
            const cp = it.nextCodepoint().?;
            if (cli.whitespace(cp)) continue;
            try limits.check(starts.items.len, 1, limits.max.tokens);
            if (starts.items.len != 0) {
                buf[used] = ' ';
                used += 1;
            }
            try starts.append(a, @intCast(used));
            if (cp == '"' or cp == '\'') {
                const quote: u8 = @intCast(cp);
                while (it.i < input.len) {
                    const ch = input[it.i];
                    it.i += 1;
                    if (ch == quote) break;
                    if (ch == '\\' and it.i < input.len and input[it.i] == quote) {
                        it.i += 1;
                        buf[used] = quote;
                    } else buf[used] = ch;
                    used += 1;
                } else {
                    // An unmatched opening quote is literal; only unquoted whitespace splits it.
                    it.i = begin;
                    used = starts.items[starts.items.len - 1];
                }
            } else it.i = begin;
            const tail = it.i;
            var end = tail;
            while (it.nextCodepoint()) |ch| {
                if (cli.whitespace(ch)) break;
                end = it.i;
            }
            @memcpy(buf[used..][0 .. end - tail], input[tail..end]);
            used += end - tail;
        }
        return .{ .joined = buf[0..used], .starts = starts.items };
    }
    fn slice(self: Args, start: usize, count: usize) Bytes {
        if (count == 0 or start >= self.starts.len) return "";
        const end = start +| count;
        const last = if (end >= self.starts.len) self.joined.len else self.starts[end] - 1;
        return self.joined[self.starts[start]..last];
    }
    fn get(self: Args, target: Bytes) Bytes {
        if (target[0] == '@' or target[0] == 'A') return self.joined;
        const n = number(target);
        return if (n == 0) "" else self.slice(n - 1, 1);
    }
};

fn digits(s: Bytes) usize {
    var n: usize = 0;
    while (n < s.len and std.ascii.isDigit(s[n])) n += 1;
    return n;
}
fn number(s: Bytes) usize {
    var n: usize = 0;
    for (s) |ch| n = n *| 10 +| (ch - '0');
    return n;
}
fn targetLength(s: Bytes) usize {
    if (std.mem.startsWith(u8, s, "ARGUMENTS")) return "ARGUMENTS".len;
    if (s.len != 0 and s[0] == '@') return 1;
    return digits(s);
}

const Match = struct { end: usize, value: Bytes };
fn placeholder(t: Bytes, args: Args, last_brace: ?usize) ?Match {
    // t starts just after '$'. A malformed expression leaves its '$' literal.
    const simple = targetLength(t);
    if (simple > 0) return .{ .end = simple, .value = args.get(t[0..simple]) };
    if (t.len < 5 or t[0] != '{' or last_brace == null) return null;
    const end = 1 + targetLength(t[1..]);
    if (end == 1) return null;
    if (std.mem.startsWith(u8, t[end..], ":-")) {
        if (last_brace.? < end + 2) return null;
        const close = std.mem.findScalarPos(u8, t, end + 2, '}') orelse return null;
        const value = args.get(t[1..end]);
        return .{ .end = close + 1, .value = if (value.len == 0) t[end + 2 .. close] else value };
    }
    if (!std.mem.startsWith(u8, t, "{@:")) return null;
    var i = 3 + digits(t[3..]);
    if (i == 3 or i == t.len) return null;
    const start = number(t[3..i]) -| 1;
    var count: usize = std.math.maxInt(usize);
    if (t[i] == ':') {
        const l = i + 1;
        i = l + digits(t[l..]);
        if (i == l or i == t.len) return null;
        count = number(t[l..i]);
    }
    return if (t[i] == '}') .{ .end = i + 1, .value = args.slice(start, count) } else null;
}

pub fn expand(a: Allocator, body: Bytes, input: Bytes) !Bytes {
    if (std.mem.findScalar(u8, body, '$') == null) return body;
    const args = try Args.parse(a, input);
    const last = std.mem.findScalarLast(u8, body, '}');
    var out: std.ArrayList(u8) = .empty;
    var pos: usize = 0;
    while (std.mem.findScalarPos(u8, body, pos, '$')) |dollar| {
        try limits.append(a, &out, body[pos..dollar], limits.max.frame);
        pos = dollar + 1;
        const remaining = if (last != null and last.? >= pos) last.? - pos else null;
        if (placeholder(body[pos..], args, remaining)) |found| {
            try limits.append(a, &out, found.value, limits.max.frame);
            pos += found.end;
        } else try limits.append(a, &out, "$", limits.max.frame);
    }
    try limits.append(a, &out, body[pos..], limits.max.frame);
    return out.items;
}

test "quoted empties, Unicode whitespace, slices and defaults are substituted once" {
    const t = std.testing;
    var pool = std.heap.ArenaAllocator.init(t.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    try t.expectEqualStrings("|fallback|a\nb\tc|$1|a\nb\tc $1|$@", try expand(a, "$1|${1:-fallback}|$2|$3|${@:2:2}|${4:-$@}", "''\u{3000}\"a\nb\tc\" $1"));
    try t.expectEqualStrings("say \"hi\" don't 'unfinished text", try expand(a, "$ARGUMENTS", "\"say \\\"hi\\\"\" don't 'unfinished  text"));
    try t.expectEqualStrings("ab|a|a b|${1}|${@:}|", try expand(a, "$1$2|${@:0:1}|$@|${1}|${@:}|$999999999999999999999999", "a b"));
}
