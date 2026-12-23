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
    try t.expectEqualStrings("think", m.content[0].thinking.thinking);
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

test "an OpenRouter-like model name never authorizes billing fields on the fixed OpenAI route" {
    var pool = std.heap.ArenaAllocator.init(t.allocator);
    defer pool.deinit();
    var d = chat.Decoder.init(pool.allocator(), t.allocator, .{}, .{ .provider = "openai", .id = "openrouter/m" });
    defer d.deinit();
    try d.feed(
        \\data: {"choices":[{"delta":{"content":"ok"},"finish_reason":"stop"}],"usage":{"prompt_tokens":1,"completion_tokens":3,"reasoning_tokens":1,"cost":4,"is_byok":false}}
    );
    const u = (try d.finish()).usage.?;
    try t.expectEqual(1, u.reasoning.?);
    try t.expect(u.cost == null);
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

const Bytes = []const u8;
fn call(id: Bytes) msg.Block {
    return .{ .call = .{ .id = id, .name = "read", .arguments = .{ .bytes = "{}" }, .thoughtSignature = "original" } };
}

test "pending calls span system patches; synthetic results never enter history" {
    var pool = std.heap.ArenaAllocator.init(t.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var log: msg.History = .{};
    defer log.deinit(t.allocator);
    const calls = [_]msg.Block{ call("call|one"), call("call|two") };
    _ = try log.append(t.allocator, .{ .role = .assistant, .stopReason = .toolUse, .model = "foreign", .provider = "local", .api = "openai-responses", .content = &calls });
    _ = try log.append(t.allocator, try msg.Message.text(a, .system, "patch"));
    _ = try log.append(t.allocator, .{ .role = .toolResult, .toolCallId = "call|two", .toolName = "read", .content = &.{.{ .text = "second" }} });
    _ = try log.append(t.allocator, try msg.Message.text(a, .custom, "next"));
    _ = try log.append(t.allocator, .{ .role = .assistant, .stopReason = .toolUse, .content = &.{call("end")} });
    const original = try wire.encode(a, log.entries.items);
    const request = try wire.parse(a, try chat.request(a, .{ .id = "mock" }, log.entries.items));
    const rows = wire.field(request, "messages").?.array.items;
    try t.expectEqual(7, rows.len);
    try t.expectEqualStrings("patch", (try wire.str(rows[0], "content")).?);
    try t.expectEqualStrings("call_one", (try wire.str(wire.field(rows[1], "tool_calls").?.array.items[0], "id")).?);
    try t.expectEqualStrings("call_two", (try wire.str(rows[2], "tool_call_id")).?);
    try t.expectEqualStrings("second", (try wire.str(rows[2], "content")).?);
    try t.expectEqualStrings("call_one", (try wire.str(rows[3], "tool_call_id")).?);
    try t.expectEqualStrings("No result provided", (try wire.str(rows[3], "content")).?);
    try t.expectEqualStrings("user", (try wire.str(rows[4], "role")).?);
    try t.expectEqualStrings("end", (try wire.str(rows[6], "tool_call_id")).?);
    try t.expectEqualStrings(original, try wire.encode(a, log.entries.items));
    _ = try log.append(t.allocator, .{ .role = .assistant, .stopReason = .toolUse, .content = &.{ call("a|b"), call("a_b") } });
    try t.expectError(error.ToolIdCollision, chat.request(a, .{ .id = "mock" }, log.entries.items));
}

test "Pi's UTF-16 shortening vectors and three-part reasoning identity" {
    var pool = std.heap.ArenaAllocator.init(t.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var log: msg.History = .{};
    defer log.deinit(t.allocator);
    const pad: [77]u8 = @splat('k');
    const blocks = [_]msg.Block{ .{ .thinking = .{ .thinking = "plan", .thinkingSignature = "reasoning" } }, .{ .thinking = .{ .thinking = "", .thinkingSignature = "{\"field\":\"reasoning\",\"reasoning_opaque\":\"hidden\"}" } }, call(try a.print("call_a|{s}", .{&pad})), call(try a.print("💡-中|{s}", .{pad[0..56]})) };
    const m: msg.Message = .{ .role = .assistant, .model = "mock", .api = "openai-completions", .provider = "local", .stopReason = .toolUse, .content = &blocks };
    _ = try log.append(t.allocator, m);
    const same = try chat.request(a, .{ .id = "mock" }, log.entries.items);
    try t.expect(std.mem.find(u8, same, "hidden") != null and std.mem.find(u8, same, "plan") != null);
    for ([_]Bytes{ "provider", "api", "model" }) |field| {
        var foreign = m;
        if (std.mem.eql(u8, field, "provider")) foreign.provider = "else" else if (std.mem.eql(u8, field, "api")) foreign.api = "openai-responses" else foreign.model = "foreign";
        _ = try log.append(t.allocator, foreign);
        const bytes = try chat.request(a, .{ .id = "mock" }, log.entries.items[1..]);
        for ([_]Bytes{ "hidden", "plan", "original", "reasoning" }) |needle| try t.expect(std.mem.find(u8, bytes, needle) == null);
        try t.expect(std.mem.find(u8, bytes, "call_a_4bjaog1q") != null);
        try t.expect(std.mem.find(u8, bytes, "__-__16vy6e02") != null);
    }
}

test "an oversized same-model signature fails the request, not the restored history" {
    var pool = std.heap.ArenaAllocator.init(t.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const bytes = try a.alloc(u8, @import("../limits.zig").max.frame + 1);
    for ([_]bool{ false, true }) |legacy| {
        @memset(bytes, 'x');
        const prefix: Bytes = if (legacy) "{\"type\":\"reasoning.encrypted\",\"id\":\"r\",\"data\":\"" else "[{\"type\":\"reasoning.summary\",\"summary\":\"";
        const suffix: Bytes = if (legacy) "\"}" else "\"}]";
        @memcpy(bytes[0..prefix.len], prefix);
        @memcpy(bytes[bytes.len - suffix.len ..], suffix);
        try wire.validate(a, bytes, bytes.len);
        var detail = call("a");
        if (legacy) detail.call.thoughtSignature = bytes else detail = .{ .thinking = .{ .thinking = "", .thinkingSignature = bytes } };
        const parts = [_]msg.Block{ detail, .{ .text = "ok" } };
        var history: msg.History = .{};
        defer history.deinit(t.allocator);
        _ = try history.append(t.allocator, .{ .role = .assistant, .model = "m", .provider = "local", .api = "openai-completions", .stopReason = if (legacy) .toolUse else .stop, .content = &parts });
        try t.expectError(error.ReasoningSignatureTooLarge, chat.request(a, .{ .id = "m" }, history.entries.items));
        _ = try chat.request(a, .{ .id = "other" }, history.entries.items);
        var truncated = history.entries.items[0];
        truncated.message.stopReason = .length;
        truncated.message.content = truncated.message.content[0..1];
        const packet = try wire.parse(a, try chat.request(a, .{ .id = "m" }, &.{truncated}));
        try t.expectEqual(0, wire.field(packet, "messages").?.array.items.len);
    }
}

test "text-only requests replace runs of images without rewriting the mixed result" {
    var pool = std.heap.ArenaAllocator.init(t.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var log: msg.History = .{};
    defer log.deinit(t.allocator);
    const png = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGMQMgkDAAD4AJ3MaiF4AAAAAElFTkSuQmCC";
    const image: msg.Block = .{ .image = .{ .mimeType = "image/png", .data = png } };
    const mixed = [_]msg.Block{ .{ .text = "start" }, image, image, .{ .text = "end" } };
    _ = try log.append(t.allocator, .{ .role = .user, .content = &mixed });
    _ = try log.append(t.allocator, .{ .role = .assistant, .stopReason = .toolUse, .content = &.{ call("a"), call("b") } });
    _ = try log.append(t.allocator, .{ .role = .toolResult, .toolCallId = "a", .content = &mixed });
    const text = try chat.request(a, .{ .id = "mock", .images = .text_only }, log.entries.items);
    try t.expectEqual(2, std.mem.count(u8, text, "model does not support images"));
    try t.expect(std.mem.find(u8, text, png) == null);
    const blocked = try chat.request(a, .{ .id = "mock", .images = .blocked }, log.entries.items);
    try t.expectEqual(2, std.mem.count(u8, blocked, "Image reading is disabled."));
    try t.expect(std.mem.find(u8, blocked, png) == null);
    const visual = try chat.request(a, .{ .id = "mock" }, log.entries.items);
    try t.expectEqual(4, std.mem.count(u8, visual, png));
    try t.expect(std.mem.find(u8, visual, "No result provided").? < std.mem.find(u8, visual, "Attached image(s)").?);
    try t.expectEqualDeep(@as([]const msg.Block, &mixed), log.entries.items[2].message.content);
    _ = try log.append(t.allocator, .{ .role = .user, .content = &.{ .{ .text = "keep" }, .{ .image = .{ .data = "YWJj", .mimeType = "image/png" } } } });
    const repaired = try chat.request(a, .{ .id = "mock" }, log.entries.items);
    try t.expect(std.mem.find(u8, repaired, "YWJj") == null and std.mem.find(u8, repaired, "keep") != null);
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
