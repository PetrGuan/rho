//! Byte framing. SSE and JSONL deliberately disagree on what terminates a line.
// Adapted from Pi's utils/sse.ts and modes/rpc/jsonl.ts (MIT, Earendil Inc.).
const std = @import("std");
const limits = @import("../limits.zig");
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
const Value = std.json.Value;

/// Values are owned by arena. Missing fields are distinct from an explicit JSON null.
pub fn parse(arena: Allocator, input: Bytes) !Value {
    return parseLimited(arena, input, limits.max.frame);
}

pub fn parseLimited(arena: Allocator, input: Bytes, maximum: usize) !Value {
    try validate(arena, input, maximum);
    return std.json.parseFromSliceLeaky(Value, arena, input, .{});
}

pub fn validate(arena: Allocator, input: Bytes, maximum: usize) !void {
    _ = try tokenCount(arena, input, maximum);
}

pub fn tokenCount(arena: Allocator, input: Bytes, maximum: usize) !usize {
    try limits.check(0, input.len, maximum);
    if (!std.unicode.utf8ValidateSlice(input)) return error.InvalidUtf8;
    // Bound expansion of tiny nested objects before materializing the tree.
    var scanner = std.json.Scanner.initCompleteInput(arena, input);
    defer scanner.deinit();
    var count: usize = 0;
    while (try scanner.next() != .end_of_document) {
        count += 1;
        if (count > limits.max.tokens or scanner.stackHeight() > limits.max.depth) return error.LimitExceeded;
    }
    return count;
}

pub fn field(value: Value, key: Bytes) ?Value {
    return if (value == .object) value.object.get(key) else null;
}

pub fn str(value: Value, key: Bytes) !?Bytes {
    const v = field(value, key) orelse return null;
    return switch (v) {
        .null => null,
        .string => v.string,
        else => error.ExpectedString,
    };
}

pub fn number(value: Value, key: Bytes) !?u64 {
    const v = field(value, key) orelse return null;
    if (v == .null) return null;
    if (v != .integer or v.integer < 0) return error.ExpectedUnsigned;
    return @intCast(v.integer);
}

pub fn encodedSize(v: anytype) !u64 {
    var buf: [4096]u8 = undefined;
    var sink = std.Io.Writer.Discarding.init(&buf);
    try std.json.Stringify.value(v, .{ .emit_null_optional_fields = false }, &sink.writer);
    return sink.fullCount();
}

/// Check a shallow generated protocol frame before committing its associated mutation.
pub fn checkFrame(gpa: Allocator, v: anytype) !void {
    const size = try encodedSize(v);
    if (size > limits.max.frame) return error.LimitExceeded;
    // A JSON scanner can split one escaped string into many tokens.
    if (size <= limits.max.tokens) return;
    _ = try measure(gpa, v, @intCast(size));
}

pub const Cost = struct { bytes: usize = 0, tokens: usize = 0 };
pub fn frameCost(gpa: Allocator, v: anytype) !Cost {
    const size = try encodedSize(v);
    if (size > limits.max.frame) return error.LimitExceeded;
    return measure(gpa, v, @intCast(size));
}
fn measure(gpa: Allocator, v: anytype, size: usize) !Cost {
    var small: [512]u8 = undefined;
    const buf = if (size <= small.len) small[0..size] else try gpa.alloc(u8, size);
    defer if (size > small.len) gpa.free(buf);
    var w = std.Io.Writer.fixed(buf);
    try std.json.Stringify.value(v, .{ .emit_null_optional_fields = false }, &w);
    return .{ .bytes = size, .tokens = try tokenCount(gpa, w.buffered(), limits.max.frame) };
}

pub fn encode(a: Allocator, v: anytype) ![]u8 {
    return std.json.Stringify.valueAlloc(a, v, .{ .emit_null_optional_fields = false });
}

/// A value borrowed from a validated, complete row; preserve spelling, escapes and number precision.
pub const Span = struct {
    bytes: Bytes,
    pub fn jsonParse(_: Allocator, s: *std.json.Scanner, _: std.json.ParseOptions) !Span {
        _ = try s.peekNextTokenType();
        const start = s.cursor;
        try s.skipValue();
        return .{ .bytes = s.input[start..s.cursor] };
    }
};

/// Only for constants or complete JSON values accepted by parse, never streamed previews.
pub const Raw = struct {
    bytes: Bytes,
    pub fn jsonStringify(v: Raw, w: *std.json.Stringify) !void {
        // Literal CR/LF can only be whitespace between tokens in validated JSON.
        // They would split JSONL records; preserve escapes and the original argument bytes.
        try w.beginWriteRaw();
        var parts = std.mem.tokenizeAny(u8, v.bytes, "\r\n");
        while (parts.next()) |s| try w.writer.writeAll(s);
        w.endWriteRaw();
    }
};

pub const Structured = union(enum) {
    text: Bytes,
    json: Raw,

    pub fn jsonStringify(self: Structured, w: *std.json.Stringify) !void {
        switch (self) {
            .text => |s| try w.write(s),
            .json => |v| try w.write(v),
        }
    }
};

pub const Framer = struct {
    kind: enum { jsonl, sse },
    allocator: Allocator,
    line: std.ArrayList(u8) = .empty,
    data: std.ArrayList(u8) = .empty,
    name: std.ArrayList(u8) = .empty,
    has_data: bool = false,
    after_cr: bool = false,
    recover_jsonl: bool = false,
    jsonl_limit: usize = limits.max.frame,
    discarding: bool = false,
    size: usize = 0,

    pub fn deinit(self: *Framer) void {
        self.line.deinit(self.allocator);
        self.data.deinit(self.allocator);
        self.name.deinit(self.allocator);
    }

    /// Each new byte is scanned once. onFrame borrows both slices only during the call.
    pub fn feed(self: *Framer, input: Bytes, sink: anytype) !void {
        var pos: usize = 0;
        while (pos < input.len) {
            if (self.after_cr) {
                self.after_cr = false;
                if (input[pos] == '\n') {
                    pos += 1;
                    continue;
                }
            }
            const sep: Bytes = if (self.kind == .sse) "\r\n" else "\n";
            const at = std.mem.findAnyPos(u8, input, pos, sep) orelse input.len;
            const maximum = if (self.kind == .jsonl) self.jsonl_limit else limits.max.frame;
            if (self.kind == .jsonl and self.recover_jsonl and (self.discarding or at - pos > maximum - self.size)) {
                self.line.clearRetainingCapacity();
                self.size = 0;
                if (!self.discarding) try sink.onFrame("", "");
                self.discarding = at == input.len;
                if (self.discarding) return;
                pos = at + 1;
                continue;
            }
            try limits.check(self.size, at - pos, maximum);
            self.size += at - pos;
            try self.line.appendSlice(self.allocator, input[pos..at]);
            if (at == input.len) break;
            self.after_cr = input[at] == '\r';
            try self.finishLine(sink);
            pos = at + 1;
        }
    }

    pub fn end(self: *Framer, sink: anytype) !void {
        if (self.line.items.len != 0) try self.finishLine(sink);
        if (self.kind == .sse) try self.flush(sink);
    }

    fn finishLine(self: *Framer, sink: anytype) !void {
        const line = self.line.items;
        defer self.line.clearRetainingCapacity();
        if (self.kind == .jsonl) {
            // parse() rejects malformed UTF-8 per record; retain framing for the following command.
            self.size = 0;
            return sink.onFrame("", std.mem.cutSuffix(u8, line, "\r") orelse line);
        }
        if (!std.unicode.utf8ValidateSlice(line)) return error.InvalidUtf8;
        if (line.len == 0) return self.flush(sink);
        const colon = std.mem.findScalar(u8, line, ':') orelse line.len;
        const key = line[0..colon];
        const raw = if (colon == line.len) "" else line[colon + 1 ..];
        const val = std.mem.cutPrefix(u8, raw, " ") orelse raw;
        if (std.mem.eql(u8, key, "event")) {
            self.name.clearRetainingCapacity();
            try self.name.appendSlice(self.allocator, val);
        } else if (std.mem.eql(u8, key, "data")) {
            if (self.has_data) try self.data.append(self.allocator, '\n');
            try self.data.appendSlice(self.allocator, val);
            self.has_data = true;
        }
    }

    fn flush(self: *Framer, sink: anytype) !void {
        defer {
            self.name.clearRetainingCapacity();
            self.data.clearRetainingCapacity();
            self.has_data = false;
            self.size = 0;
        }
        if (self.has_data or self.name.items.len > 0) try sink.onFrame(self.name.items, self.data.items);
    }
};

test {
    _ = @import("sse_reference_test.zig");
}

const Probe = struct {
    received: usize = 0,
    expected: []const [2]Bytes,
    pub fn onFrame(self: *Probe, name: Bytes, data: Bytes) !void {
        try std.testing.expect(self.received < self.expected.len);
        const pair = self.expected[self.received];
        try std.testing.expectEqualStrings(pair[0], name);
        try std.testing.expectEqualStrings(pair[1], data);
        self.received += 1;
    }
};

test "SSE multiline data, CRLF straddling UTF-8, no blank line at EOF" {
    const input = ": hi\r\n\r\nevent: x\r\ndata: α\r\ndata:  你🌊\r\n\r\ndata: last";
    var random = std.Random.DefaultPrng.init(0x72686f);
    for (0..input.len + 64) |split| {
        var f: Framer = .{ .allocator = std.testing.allocator, .kind = .sse };
        defer f.deinit();
        var p: Probe = .{ .expected = &.{ .{ "x", "α\n 你🌊" }, .{ "", "last" } } };
        if (split <= input.len) {
            try f.feed(input[0..split], &p);
            try f.feed(input[split..], &p);
        } else {
            var i: usize = 0;
            while (i < input.len) {
                const next = @min(input.len, i + 1 + @as(usize, if (split == input.len + 1) 0 else random.random().int(u3)));
                try f.feed(input[i..next], &p);
                i = next;
            }
        }
        try f.end(&p);
        try f.end(&p);
        try std.testing.expectEqual(2, p.received);
    }
}

test "standalone CR, LF and comments never leak an event name to the next frame" {
    var f: Framer = .{ .allocator = std.testing.allocator, .kind = .sse };
    defer f.deinit();
    var p: Probe = .{ .expected = &.{ .{ "note", "one\ntwo" }, .{ "", "three" } } };
    try f.feed("event: note\rdata:one\rdata: two\r\r:comment\n\ndata: three\n\n", &p);
    try f.end(&p);
    try std.testing.expectEqual(2, p.received);
}

test "JSONL splits only LF, not unicode separators or CR" {
    var f: Framer = .{ .allocator = std.testing.allocator, .kind = .jsonl };
    defer f.deinit();
    var p: Probe = .{ .expected = &.{ .{ "", "a\u{2028}你\u{2029}🌊\rb" }, .{ "", "c" } } };
    const bytes = "a\u{2028}你\u{2029}🌊\rb\r\nc";
    for (0..bytes.len) |i| try f.feed(bytes[i..][0..1], &p);
    try f.end(&p);
    try std.testing.expectEqual(2, p.received);
}

test "pretty tool JSON is one physical record, escaped newlines stay intact" {
    const t = std.testing;
    const raw: Raw = .{ .bytes = "{\r\n \"s\":\"a\\nb\"\n}" };
    const line = try encode(t.allocator, .{ .args = raw });
    defer t.allocator.free(line);
    try t.expectEqualStrings("{\"args\":{ \"s\":\"a\\nb\"}}", line);
}

test "JSON boundary rejects malformed, duplicate, overdeep and oversized data" {
    var pool = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const v = try parse(a, "{\"a\":null,\"b\":0,\"c\":\"\"}");
    try std.testing.expect(field(v, "absent") == null and field(v, "a").? == .null);
    try std.testing.expectEqual(0, (try number(v, "b")).?);
    try std.testing.expectEqualStrings("", (try str(v, "c")).?);
    try std.testing.expectError(error.DuplicateField, parse(a, "{\"k\":0,\"k\":1}"));
    try std.testing.expectError(error.InvalidUtf8, parse(a, "\"\xff\""));
    var nested: [258]u8 = undefined;
    @memset(nested[0..129], '[');
    @memset(nested[129..], ']');
    _ = try parse(a, nested[1..257]);
    try std.testing.expectError(error.LimitExceeded, parse(a, &nested));
    var f: Framer = .{ .allocator = a, .kind = .sse };
    var sink: Probe = .{ .expected = &.{} };
    const part: [1024]u8 = @splat('x');
    for (0..limits.max.frame / part.len) |_| try f.feed(&part, &sink);
    try std.testing.expectError(error.LimitExceeded, f.feed("y", &sink));
}
