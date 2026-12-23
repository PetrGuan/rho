const std = @import("std");
const t = std.testing;
const mistral = @import("mistral.zig");
const msg = @import("../protocol/message.zig");
const wire = @import("../protocol/wire.zig");
const Cancel = @import("../platform.zig").Cancel;
const Bytes = []const u8;
const opts = mistral.Options{ .model = "glm" };

test "empty strings and typed empty deltas do not split replay or leak interleaved call buffers" {
    var pool = std.heap.ArenaAllocator.init(t.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var d = mistral.Decoder.init(a, t.allocator, opts);
    defer d.deinit();
    const start =
        \\data: {"id":"","choices":[{"delta":{"content":["",{"type":"thinking","thinking":[{"text":"one"}]}]}}]}
        \\
        \\data: {"id":"first","choices":[{"delta":{"content":""}}],"usage":{"prompt_tokens_details":{"cached_tokens":3}}}
        \\
        \\data: {"id":"later","choices":[{"delta":{"content":[{"type":"text","text":""},{"type":"thinking","thinking":[{"text":" two"}]},"answer"]}}]}
        \\
        \\data: {"choices":[{"delta":{"content":"","tool_calls":[{"index":0,"id":"abc123456","function":{"name":"read","arguments":"{\"q\":"}},{"index":1,"function":{"name":"read","arguments":"{\"p\":"}}]}}]}
        \\
        \\
    ;
    for (0..start.len) |i| try d.feed(start[i..][0..1]);
    const partial = d.partial();
    try t.expectEqual(4, partial.content.len);
    try t.expectEqualStrings("one two", partial.content[0].thinking.thinking);
    try t.expectEqualStrings("answer", partial.content[1].text);
    for (partial.content[2..]) |block| try t.expectEqualStrings("{}", block.call.arguments.bytes);
    try d.feed(
        \\data: {"choices":[{"delta":{"content":"","tool_calls":[{"index":1,"id":"def123456","function":{"name":"","arguments":"2}"}},{"index":0,"id":"null","function":{"arguments":"1}"}}]},"finish_reason":"tool_calls"}]}
        \\
        \\data: {"choices":[],"usage":{"prompt_tokens":10,"completion_tokens":4}}
    );
    const m = try d.finish();
    try t.expectEqualStrings("first", m.responseId.?);
    try t.expect(m.stopReason == .toolUse and m.usage.?.input == 7 and m.usage.?.cacheRead == 3 and m.usage.?.totalTokens == 14);
    try t.expectEqualStrings("{\"q\":1}", m.content[2].call.arguments.bytes);
    try t.expectEqualStrings("{\"p\":2}", m.content[3].call.arguments.bytes);
    try t.expectEqualStrings("def123456", m.content[3].call.id);
    try t.expectEqualStrings("{}", d.partial().content[2].call.arguments.bytes);
    var h: msg.History = .{};
    defer h.deinit(t.allocator);
    _ = try h.append(t.allocator, m);
    for (m.content[2..], 0..) |block, i| {
        if (i == 1) _ = try h.append(t.allocator, try msg.Message.text(a, .system, "update"));
        _ = try h.append(t.allocator, .{ .role = .toolResult, .toolCallId = block.call.id, .toolName = "read", .content = &.{.{ .text = "ok" }} });
    }
    const doc = try wire.parse(a, try mistral.request(a, opts, h.entries.items));
    const frames = wire.field(doc, "messages").?.array.items;
    try t.expectEqualStrings("system", (try wire.str(frames[0], "role")).?);
    const content = wire.field(frames[1], "content").?.array.items;
    try t.expectEqual(2, content.len);
    try t.expectEqualStrings("one two", (try wire.str(wire.field(content[0], "thinking").?.array.items[0], "text")).?);
    try t.expectEqualStrings("abc123456", (try wire.str(frames[2], "tool_call_id")).?);
    try t.expectEqualStrings("def123456", (try wire.str(frames[3], "tool_call_id")).?);
}

test "DONE ends the same stream across chunk boundaries and object arguments retain precision" {
    var pool = std.heap.ArenaAllocator.init(t.allocator);
    defer pool.deinit();
    const stream =
        \\data: {"choices":[{"delta":{"tool_calls":[{"index":0,"function":{"name":"read","arguments":{"value":9007199254740993.0}}}]},"finish_reason":"tool_calls"}]}
        \\
        \\data: [DONE]
        \\
        \\
    ;
    const extra = "event: error\ndata: {}\n\n";
    for ([_]bool{ true, false }) |split| {
        var d = mistral.Decoder.init(pool.allocator(), t.allocator, opts);
        defer d.deinit();
        if (split) {
            try d.feed(stream);
            try d.feed(extra);
        } else try d.feed(stream ++ extra);
        const m = try d.finish();
        try t.expect(m.stopReason == .toolUse);
        try t.expectEqualStrings("{\"value\":9007199254740993.0}", m.content[0].call.arguments.bytes);
    }
}

test "partial token breakdown never replaces an explicit total in either frame order" {
    var pool = std.heap.ArenaAllocator.init(t.allocator);
    defer pool.deinit();
    const total = "data: {\"choices\":[],\"usage\":{\"total_tokens\":14}}\n\n";
    const output = "data: {\"choices\":[],\"usage\":{\"completion_tokens\":4}}\n\n";
    for ([_]Bytes{ total ++ output, output ++ total }) |tail| {
        var d = mistral.Decoder.init(pool.allocator(), t.allocator, opts);
        defer d.deinit();
        try d.feed("data: {\"choices\":[{\"finish_reason\":\"stop\"}]}\n\n");
        try d.feed(tail);
        const usage = (try d.finish()).usage.?;
        try t.expect(usage.totalTokens == 14 and usage.output == 4 and usage.contextIncomplete != true);
    }
}

test "truncation, a malformed later call and missing termination never authorize tools" {
    var pool = std.heap.ArenaAllocator.init(t.allocator);
    defer pool.deinit();
    for ([_]Bytes{ "model_length", "tool_calls", "" }, 0..) |reason, i| {
        var d = mistral.Decoder.init(pool.allocator(), t.allocator, opts);
        defer d.deinit();
        try d.feed(
            \\data: {"choices":[{"delta":{"tool_calls":[{"id":"a","function":{"name":"read","arguments":{"ok":1}}},{"id":"b","function":{"name":"read","arguments":"{"}}]}}]}
            \\
            \\
        );
        if (reason.len != 0) try d.feed(try pool.allocator().print("data: {{\"choices\":[{{\"finish_reason\":\"{s}\"}}]}}\n\n", .{reason}));
        switch (i) {
            0 => {
                const m = try d.finish();
                try t.expect(m.stopReason == .length and m.content[0].call.argumentsError != null and m.content[1].call.argumentsError != null);
            },
            1 => if (d.finish()) |_| return error.ExpectedFailure else |_| {},
            else => try t.expectError(error.IncompleteStream, d.finish()),
        }
        try t.expectEqualStrings("{}", d.partial().content[0].call.arguments.bytes);
    }
}

test "strict needs an explicit model capability and tool opt-in" {
    var pool = std.heap.ArenaAllocator.init(t.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var h: msg.History = .{};
    defer h.deinit(t.allocator);
    _ = try h.append(t.allocator, .{ .role = .system, .toolsAdded = &.{.{ .name = "read", .description = "read", .parameters = .{ .bytes = "{\"type\":\"object\"}" } }} });
    var config = opts;
    config.strict = &.{.{ .name = "read", .policy = .prefer }};
    for ([_]bool{ false, true }) |supported| {
        config.supports_strict = supported;
        const doc = try wire.parse(a, try mistral.request(a, config, h.entries.items));
        const tool = wire.field(doc, "tools").?.array.items[0];
        try t.expectEqual(supported, wire.field(wire.field(tool, "function").?, "strict").?.bool);
    }
    config.supports_strict = false;
    config.strict = &.{.{ .name = "read", .policy = .require }};
    try t.expectError(error.StrictUnavailable, mistral.request(a, config, h.entries.items));
}

const Fixture = struct {
    now: i64 = 0,
    delay: i64,
    closed: bool = false,
    reads: usize = 0,

    fn clock(ctx: ?*anyopaque) i64 {
        const self: *Fixture = @ptrCast(@alignCast(ctx.?));
        return self.now;
    }
    fn open(ctx: *anyopaque, _: Bytes, _: mistral.Wait) !mistral.Reader {
        const self: *Fixture = @ptrCast(@alignCast(ctx));
        self.now += self.delay;
        return .{ .ctx = self, .next = next, .close = close };
    }
    fn next(ctx: *anyopaque, _: *const Cancel) !?Bytes {
        const self: *Fixture = @ptrCast(@alignCast(ctx));
        self.now += 120000;
        self.reads += 1;
        return switch (self.reads) {
            1 => "data: {\"choices\":[{\"delta\":{\"content\":\"ok\"},\"finish_reason\":\"stop\"}]}\n\n",
            2 => "data: [DONE]\n\n",
            else => error.UnexpectedRead,
        };
    }
    fn close(ctx: *anyopaque) void {
        const self: *Fixture = @ptrCast(@alignCast(ctx));
        self.closed = true;
    }
};

test "the header deadline is detached before lengthy generation" {
    var pool = std.heap.ArenaAllocator.init(t.allocator);
    defer pool.deinit();
    for ([_]i64{ 10, 9 }) |delay| {
        var f = Fixture{ .delay = delay };
        var config = opts;
        config.header_ms = 10;
        config.clock = .{ .ctx = &f, .get = Fixture.clock };
        const result = mistral.run(pool.allocator(), config, &.{}, .{ .ctx = &f, .open = Fixture.open });
        if (delay == 10) {
            try t.expectError(error.TransportTimeout, result);
            try t.expectEqual(0, f.reads);
        } else try t.expectEqualStrings("ok", (try result).content[0].text);
        try t.expect(f.closed);
    }
}
