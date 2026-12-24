//! One-shot SSE oracle for #158. No production framer state or provider behavior is shared.
const std = @import("std");
const Framer = @import("wire.zig").Framer;
const max = @import("../limits.zig").max.frame;
const Bytes = []const u8;
const Event = struct { name: Bytes, data: Bytes };

const Reference = struct {
    events: std.ArrayList(Event) = .empty,
    failure: ?anyerror = null,

    fn decode(a: std.mem.Allocator, input: Bytes) !Reference {
        var result: Reference = .{};
        var fields: std.ArrayList(Bytes) = .empty;
        var name: Bytes = "";
        var used: usize = 0;
        var pos: usize = 0;
        while (true) {
            const start = pos;
            while (pos < input.len and input[pos] != '\r' and input[pos] != '\n') pos += 1;
            const line = input[start..pos];
            if (line.len > max - used) {
                result.failure = error.LimitExceeded;
                return result;
            }
            if (!std.unicode.utf8ValidateSlice(line)) {
                result.failure = error.InvalidUtf8;
                return result;
            }
            used += line.len;
            if (line.len == 0) {
                if (fields.items.len != 0 or name.len != 0) {
                    try result.events.append(a, .{ .name = name, .data = try std.mem.join(a, "\n", fields.items) });
                }
                fields.clearRetainingCapacity();
                name = "";
                used = 0;
            } else {
                var pair = std.mem.splitScalar(u8, line, ':');
                const key = pair.next().?;
                const value = pair.rest();
                const body = if (value.len != 0 and value[0] == ' ') value[1..] else value;
                if (std.mem.eql(u8, key, "event")) name = body;
                if (std.mem.eql(u8, key, "data")) try fields.append(a, body);
            }
            // Treat EOF after an unterminated line as a final empty line.
            if (pos == input.len) {
                if (line.len == 0) return result;
                continue;
            }
            if (input[pos] == '\r' and pos + 1 < input.len and input[pos + 1] == '\n') pos += 1;
            pos += 1;
        }
    }
};

const Compare = struct {
    expected: []const Event,
    count: usize = 0,

    pub fn onFrame(self: *Compare, name: Bytes, data: Bytes) !void {
        if (self.count >= self.expected.len) return error.ExtraEvent;
        const event = self.expected[self.count];
        if (!std.mem.eql(u8, name, event.name) or !std.mem.eql(u8, data, event.data)) return error.EventMismatch;
        self.count += 1;
    }
};

fn compare(reference: Reference, input: Bytes, cuts: []const usize) !void {
    var f = Framer{ .allocator = std.testing.allocator, .kind = .sse };
    defer f.deinit();
    var sink = Compare{ .expected = reference.events.items };
    const failure: ?anyerror = blk: {
        var start: usize = 0;
        for (cuts) |end| {
            f.feed(input[start..end], &sink) catch |err| break :blk err;
            start = end;
        }
        f.feed(input[start..], &sink) catch |err| break :blk err;
        f.end(&sink) catch |err| break :blk err;
        try f.end(&sink);
        break :blk null;
    };
    try std.testing.expectEqual(reference.failure, failure);
    try std.testing.expectEqual(reference.events.items.len, sink.count);
}

test "SSE oracle compares ordered prefixes including empty chunks, bad UTF-8 and EOF" {
    var pool = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer pool.deinit();
    for ([_]Bytes{
        "",                                "\r\n\n:ignored\r",         "event:x\r\nevent:\r\n\r\ndata",           "event:only",
        "data:\rdata:  x:y\r\n\r\ndata:月🌊",
        "data:ok\n\n:comment\xff\r\n\r\n", "data:ok\r\rdata:\xf0\x9f", "\xef\xbb\xbfdata:first\n\ndata:next\n\n", "event: a\nevent: b\ndata\ndata:\n",
    }) |input| {
        const expected = try Reference.decode(pool.allocator(), input);
        for (0..input.len + 1) |i| {
            for (i..input.len + 1) |j| try compare(expected, input, &.{ 0, i, i, j, input.len });
        }
    }
}

test "SSE oracle checks cumulative per-event byte limit before UTF-8 validation" {
    const t = std.testing;
    const prefix = "data:ok\n\n:x\r\n";
    const input = try t.allocator.alloc(u8, prefix.len + max - 1);
    defer t.allocator.free(input);
    @memcpy(input[0..prefix.len], prefix);
    @memset(input[prefix.len..], 'x');
    input[prefix.len] = ':';
    input[input.len - 1] = 0xff;
    for (0..3) |i| {
        const sample = input[0 .. input.len - 2 + i];
        var pool = std.heap.ArenaAllocator.init(t.allocator);
        defer pool.deinit();
        const expected = try Reference.decode(pool.allocator(), sample);
        try t.expectEqual(@as(?anyerror, if (i == 2) error.LimitExceeded else null), expected.failure);
        try t.expectEqual(1, expected.events.items.len);
        try compare(expected, sample, &.{ prefix.len - 1, prefix.len, sample.len - 1 });
    }
}

test "the SSE comparator detects the minimal duplicate-tail mutant" {
    var pool = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer pool.deinit();
    const input = "data";
    const expected = try Reference.decode(pool.allocator(), input);
    var sink = Compare{ .expected = expected.events.items };
    var f = Framer{ .allocator = std.testing.allocator, .kind = .sse };
    defer f.deinit();
    try f.feed(input, &sink);
    try f.end(&sink);
    try std.testing.expectEqual(1, sink.count);
    try std.testing.expectError(error.ExtraEvent, sink.onFrame("", ""));
}
