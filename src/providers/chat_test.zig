const std = @import("std");
const t = std.testing;
const chat = @import("chat.zig");
const msg = @import("../protocol/message.zig");
const wire = @import("../protocol/wire.zig");

const first =
    \\data: {"choices":[{"delta":{"reasoning_content":"think","content":"hi","tool_calls":[{"index":0,"id":"a","function":{"name":"read","arguments":"{\"path\":"}},{"index":1,"id":"b","function":{"name":"read","arguments":"{\"path\":\"b\"}"}}]}}]}
    \\
    \\
;
const second =
    \\data: {"choices":[{"delta":{"tool_calls":[{"index":0,"function":{"arguments":"\"a\"}"}}]},"finish_reason":"tool_calls"}]}
    \\
    \\data: {"choices":[],"usage":{"prompt_tokens":18,"completion_tokens":2,"prompt_tokens_details":{"cached_tokens":5,"cache_write_tokens":3}}}
;

test "fragmented tools keep independent identities, reasoning, usage tail and raw stop" {
    var pool = std.heap.ArenaAllocator.init(t.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const model: chat.Model = .{ .id = "mock" };
    var d = chat.Decoder.init(a, t.allocator, .{}, model);
    defer d.deinit();
    const bytes = first ++ second;
    for (0..bytes.len) |i| try d.feed(bytes[i..][0..1]);
    const m = try d.finish();
    try t.expectEqual(.toolUse, m.stopReason.?);
    try t.expectEqualStrings("tool_calls", m.rawStopReason.?);
    try t.expectEqual(10, m.usage.?.input);
    try t.expectEqualStrings("think", m.content[0].thinking);
    try t.expectEqualStrings("hi", m.content[1].text);
    try t.expectEqualStrings("{\"path\":\"a\"}", m.content[2].call.arguments.bytes);
    try t.expectEqualStrings("{\"path\":\"b\"}", m.content[3].call.arguments.bytes);
    var history: msg.History = .{};
    defer history.deinit(t.allocator);
    _ = try history.append(t.allocator, m);
    const saved = try wire.parse(a, try wire.encode(a, history.entries.items));
    try t.expectEqualStrings("tool_calls", (try wire.str(saved.array.items[0], "rawStopReason")).?);
    const body = try wire.parse(a, try chat.request(a, model, history.entries.items));
    try t.expect(wire.field(body, "tools") == null);
    const assistant = wire.field(body, "messages").?.array.items[0];
    try t.expectEqualStrings("think", (try wire.str(assistant, "reasoning_content")).?);
    try t.expectEqual(2, wire.field(assistant, "tool_calls").?.array.items.len);
}

test "empty and unset tools omitted, system updates folded only on the model side" {
    var pool = std.heap.ArenaAllocator.init(t.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const model: chat.Model = .{ .id = "mock" };
    const first_body = try wire.parse(a, try chat.request(a, model, &.{}));
    try t.expect(wire.field(first_body, "tools") == null);
    var history: msg.History = .{};
    defer history.deinit(t.allocator);
    var one = try msg.Message.text(a, .system, "first");
    one.toolsAdded = &.{};
    _ = try history.append(t.allocator, one);
    _ = try history.append(t.allocator, try msg.Message.text(a, .custom, "ctx"));
    _ = try history.append(t.allocator, try msg.Message.text(a, .system, "patch"));
    const packet = try wire.parse(a, try chat.request(a, model, history.entries.items));
    try t.expect(wire.field(packet, "tools") == null);
    const items = wire.field(packet, "messages").?.array.items;
    try t.expectEqual(2, items.len);
    try t.expectEqualStrings("first\n\npatch", (try wire.str(items[0], "content")).?);
    try t.expectEqualStrings("user", (try wire.str(items[1], "role")).?);
    try t.expectEqual(.custom, history.entries.items[1].message.role);
}

test "missing finish reason requires explicit compatibility and a transport terminator" {
    const packet = "data: {\"choices\":[{\"delta\":{\"content\":\"hello\"}}]}\n\ndata: [DONE]";
    for ([_]bool{ true, false }) |strict| {
        var pool = std.heap.ArenaAllocator.init(t.allocator);
        defer pool.deinit();
        var d = chat.Decoder.init(pool.allocator(), t.allocator, .{}, .{ .id = "mock", .require_finish = strict });
        defer d.deinit();
        try d.feed(packet);
        if (strict) try t.expectError(error.IncompleteStream, d.finish()) else try t.expectEqual(.stop, (try d.finish()).stopReason.?);
    }
}

test "identity conflicts, duplicate IDs and malformed endings never complete a usable batch" {
    const cases = [_]struct { tail: []const u8, err: anyerror }{
        .{ .tail = "", .err = error.IncompleteStream },
        .{ .tail = "data: {\"choices\":[{\"finish_reason\":\"tool_calls\"}]}", .err = error.UnexpectedEndOfInput },
        .{ .tail = "data: {\"choices\":[{\"finish_reason\":\"content_filter\"}]}", .err = error.InvalidFinishReason },
        .{ .tail = "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":1,\"id\":\"a\",\"function\":{}}]}}]}", .err = error.DuplicateToolId },
        .{ .tail = "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"x\",\"function\":{}}]}}]}", .err = error.ConflictingToolId },
    };
    for (cases) |case| {
        var pool = std.heap.ArenaAllocator.init(t.allocator);
        defer pool.deinit();
        var d = chat.Decoder.init(pool.allocator(), t.allocator, .{}, .{ .id = "mock" });
        defer d.deinit();
        try d.feed(first);
        try d.feed(case.tail);
        try t.expectError(case.err, d.finish());
        if (case.err == error.InvalidFinishReason) try t.expectEqualStrings("content_filter", d.raw.?);
    }
}
