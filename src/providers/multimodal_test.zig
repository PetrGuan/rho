const std = @import("std");
const t = std.testing;
const msg = @import("../protocol/message.zig");
const wire = @import("../protocol/wire.zig");
const google = @import("google.zig");
const bedrock = @import("bedrock.zig");
const anthropic = @import("anthropic.zig");
const Cancel = @import("../platform.zig").Cancel;
const Bytes = []const u8;
const Value = std.json.Value;
const picture = msg.Block{ .image = .{ .mimeType = "image/png", .data = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGMQMgkDAAD4AJ3MaiF4AAAAAElFTkSuQmCC" } };
fn field(v: Value, key: Bytes) Value {
    return wire.field(v, key).?;
}
fn call(id: Bytes) msg.Block {
    return .{ .call = .{ .id = id, .name = "read", .arguments = .{ .bytes = "{}" }, .thoughtSignature = "AQID" } };
}
fn batch(h: *msg.History, model: Bytes, failed: bool) !void {
    _ = try h.append(t.allocator, .{ .role = .user, .content = &.{.{ .text = "read" }} });
    _ = try h.append(t.allocator, .{ .role = .assistant, .provider = "google", .model = model, .stopReason = .toolUse, .content = &.{ call("a"), call("b"), call("c") } });
    _ = try h.append(t.allocator, .{ .role = .toolResult, .toolCallId = "a", .content = &.{.{ .text = "\r\n" }} });
    _ = try h.append(t.allocator, .{ .role = .toolResult, .toolCallId = "b", .isError = failed, .content = &.{ .{ .text = " \t" }, picture } });
    _ = try h.append(t.allocator, .{ .role = .toolResult, .toolCallId = "c", .content = &.{.{ .text = "last" }} });
}

test "Gemini 2.x separates images in place; prefixed 3+ nests the same results without mutating history" {
    var pool = std.heap.ArenaAllocator.init(t.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    for ([_]Bytes{ "gemini-2.5-flash", "prefix-Gemini-live-2", "gemini-3", "prefix-gemini-4-pro" }, 0..) |model, i| {
        var h: msg.History = .{};
        defer h.deinit(t.allocator);
        try batch(&h, model, false);
        const original = try wire.encode(a, h.entries.items);
        const body = try google.request(a, .{ .model = model }, h.entries.items);
        const rows = field(try wire.parse(a, body), "contents").array.items;
        try t.expectEqual(@as(usize, if (i < 2) 5 else 3), rows.len);
        const parts = field(rows[2], "parts").array.items;
        const first = field(parts[0], "functionResponse");
        const second = field(parts[1], "functionResponse");
        try t.expectEqualStrings("", field(field(first, "response"), "output").string);
        try t.expectEqualStrings("(see attached image)", field(field(second, "response"), "output").string);
        try t.expect((wire.field(second, "id") != null) == (i >= 2));
        try t.expect(std.mem.find(u8, body, "thoughtSignature") != null);
        if (i < 2) {
            try t.expect(wire.field(second, "parts") == null);
            try t.expectEqualStrings("Tool result image:", field(field(rows[3], "parts").array.items[0], "text").string);
        } else {
            try t.expectEqual(3, parts.len);
            try t.expectEqualStrings(picture.image.data, field(field(field(second, "parts").array.items[0], "inlineData"), "data").string);
        }
        try t.expectEqualStrings(original, try wire.encode(a, h.entries.items));
    }
}

test "Vertex batches all results before standalone images; a foreign tool turn needs a fresh user message" {
    var pool = std.heap.ArenaAllocator.init(t.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var h: msg.History = .{};
    defer h.deinit(t.allocator);
    try batch(&h, "gemini-2", false);
    std.mem.swap(msg.Entry, &h.entries.items[2], &h.entries.items[4]);
    const body = try google.request(a, .{ .model = "gemini-2", .vertex = true }, h.entries.items);
    const rows = field(try wire.parse(a, body), "contents").array.items;
    try t.expectEqual(4, rows.len);
    try t.expectEqual(3, field(rows[2], "parts").array.items.len);
    const last = field(rows[2], "parts").array.items[2];
    try t.expectEqualStrings("last", field(field(field(last, "functionResponse"), "response"), "output").string);
    try t.expectError(error.MissingThoughtSignature, google.request(a, .{ .model = "gemini-3" }, h.entries.items));
    _ = try h.append(t.allocator, .{ .role = .user, .content = &.{.{ .text = "continue" }} });
    const changed = try google.request(a, .{ .model = "gemini-3" }, h.entries.items);
    try t.expect(std.mem.find(u8, changed, "thoughtSignature") == null);
}

test "Bedrock groups parallel results, moves only Claude error images and appends cache points last" {
    var pool = std.heap.ArenaAllocator.init(t.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var h: msg.History = .{};
    defer h.deinit(t.allocator);
    try batch(&h, "gemini-3", true);
    for ([_]Bytes{ "anthropic.claude-sonnet-4-6", "nova" }, 0..) |model, i| {
        const payload = try bedrock.request(a, .{ .model = model, .cache = .long }, h.entries.items, false);
        const rows = field(try wire.parse(a, payload.body), "messages").array.items;
        try t.expectEqual(3, rows.len);
        const blocks = field(rows[2], "content").array.items;
        for (blocks[0..3]) |part| try t.expect(wire.field(part, "toolResult") != null);
        const error_block = field(field(blocks[1], "toolResult"), "content").array.items[0];
        if (i == 0) {
            try t.expect(wire.field(error_block, "text") != null and wire.field(blocks[4], "image") != null);
            try t.expectEqualStrings("1h", field(field(blocks[5], "cachePoint"), "ttl").string);
        } else try t.expect(blocks.len == 3 and wire.field(error_block, "image") != null);
    }
}

test "Bedrock buffers redacted bytes outside partials, preserves raw keys and binds reasoning to system and tools" {
    var pool = std.heap.ArenaAllocator.init(t.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const opts = bedrock.Options{ .model = "nova" };
    const initial = try bedrock.request(a, opts, &.{}, false);
    var d = try bedrock.Decoder.init(a, opts, initial.prefix);
    try d.feed(
        \\{"contentBlockDelta":{"contentBlockIndex":0,"delta":{"reasoningContent":{"signature":"discard","redactedContent":"AQ=="}}}}
    );
    try d.feed(
        \\{"contentBlockDelta":{"contentBlockIndex":0,"delta":{"reasoningContent":{"redactedContent":"AgM="}}}}
    );
    try d.feed(
        \\{"contentBlockStart":{"contentBlockIndex":1,"start":{"toolUse":{"toolUseId":"id","name":"read"}}}}
    );
    try d.feed(
        \\{"contentBlockDelta":{"contentBlockIndex":1,"delta":{"toolUse":{"input":"{\"k\":[{\"\":\"\"}]"}}}}
    );
    try t.expectEqualStrings("{}", d.partial().content[1].call.arguments.bytes);
    try t.expect(d.partial().content[0].thinking.thinkingSignature == null);
    try d.feed(
        \\{"contentBlockDelta":{"contentBlockIndex":1,"delta":{"toolUse":{"input":"}"}}}}
    );
    try d.feed("{\"contentBlockStop\":{\"contentBlockIndex\":1}}");
    try d.feed("{\"messageStop\":{\"stopReason\":\"tool_use\"}}");
    try d.feed(
        \\{"metadata":{"usage":{"cacheWriteInputTokens":7,"cacheDetails":[{"ttl":"1h","inputTokens":2}]}}}
    );
    const answer = try d.finish();
    try t.expectEqualStrings("AQID", answer.content[0].thinking.thinkingSignature.?);
    try t.expectEqualStrings("{\"k\":[{\"\":\"\"}]}", answer.content[1].call.arguments.bytes);
    try t.expectEqual(2, answer.usage.?.cacheWrite1h.?);
    var h: msg.History = .{};
    defer h.deinit(t.allocator);
    _ = try h.append(t.allocator, answer);
    _ = try h.append(t.allocator, .{ .role = .toolResult, .toolCallId = "id", .content = &.{.{ .text = "done" }} });
    const same = (try bedrock.request(a, opts, h.entries.items, false)).body;
    try t.expect(std.mem.find(u8, same, "\"redactedContent\":\"AQID\"") != null);
    try t.expect(std.mem.find(u8, same, "\"k\":[{}]") != null);
    _ = try h.append(t.allocator, .{ .role = .system, .content = &.{.{ .text = "new rules" }} });
    const changed = (try bedrock.request(a, opts, h.entries.items, false)).body;
    try t.expect(std.mem.find(u8, changed, "AQID") == null);
    try t.expectEqualStrings("{\"k\":[{\"\":\"\"}]}", h.entries.items[0].message.content[1].call.arguments.bytes);
}

test "editing a message before a signed Bedrock reply invalidates its prefix" {
    var pool = std.heap.ArenaAllocator.init(t.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const opts = bedrock.Options{ .model = "anthropic.claude-sonnet-4-6", .cache = .long };
    var h: msg.History = .{};
    defer h.deinit(t.allocator);
    _ = try h.append(t.allocator, .{ .role = .user, .content = &.{.{ .text = "before" }} });
    const first = try bedrock.request(a, opts, h.entries.items, false);
    _ = try h.append(t.allocator, .{
        .role = .assistant,
        .model = opts.model,
        .provider = opts.provider,
        .api = "bedrock-converse-stream",
        .reasoningPrefix = &first.prefix,
        .content = &.{.{ .thinking = .{ .thinking = "reason", .thinkingSignature = "signature-token" } }},
    });
    const same = try bedrock.request(a, opts, h.entries.items, false);
    try t.expect(std.mem.find(u8, same.body, "signature-token") != null);
    h.entries.items[0].message.content = &.{.{ .text = "after" }};
    const changed = try bedrock.request(a, opts, h.entries.items, false);
    try t.expect(std.mem.find(u8, changed.body, "signature-token") == null);
}

test "Bedrock max_tokens takes precedence over a truncated tool buffer" {
    var pool = std.heap.ArenaAllocator.init(t.allocator);
    defer pool.deinit();
    var d = try bedrock.Decoder.init(pool.allocator(), .{ .model = "test" }, @splat('0'));
    try d.feed(
        \\{"contentBlockStart":{"contentBlockIndex":0,"start":{"toolUse":{"toolUseId":"id","name":"read"}}}}
    );
    try d.feed(
        \\{"contentBlockDelta":{"contentBlockIndex":0,"delta":{"toolUse":{"input":"{\"x\":"}}}}
    );
    try d.feed("{\"contentBlockStop\":{\"contentBlockIndex\":0}}");
    try d.feed("{\"messageStop\":{\"stopReason\":\"max_tokens\"}}");
    const answer = try d.finish();
    try t.expect(answer.stopReason == .length and answer.content[0].call.argumentsError != null);
}

test "Bedrock strict falls back only on an explicit pre-stream rejection" {
    const Fake = struct {
        attempts: usize = 0,
        reject: bool,
        fn open(ctx: *anyopaque, body: Bytes, _: *const Cancel) !anthropic.Open {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.attempts += 1;
            try t.expect((std.mem.find(u8, body, "\"strict\":true") != null) == (self.attempts == 1));
            if (self.reject and self.attempts == 1) return .{ .rejected = .{ .category = "ValidationException", .status = 400, .message = "Too many strict tools (32)" } };
            return .{ .accepted = .{ .ctx = self, .read = read, .close = close } };
        }
        fn read(_: *anyopaque, _: std.mem.Allocator, _: *const Cancel) !msg.Message {
            return error.ValidationException;
        }
        fn close(_: *anyopaque) void {}
    };
    var h: msg.History = .{};
    defer h.deinit(t.allocator);
    _ = try h.append(t.allocator, .{ .role = .system, .toolsAdded = &.{.{ .name = "read", .description = "read", .parameters = .{ .bytes = "{}" } }} });
    for ([_]bool{ false, true }) |reject| {
        var fake: Fake = .{ .reject = reject };
        const opts = bedrock.Options{ .model = "test", .supports_strict = true, .strict = &.{.{ .name = "read", .policy = .prefer }} };
        try t.expectError(error.ValidationException, bedrock.run(t.allocator, opts, h.entries.items, .{ .ctx = &fake, .open = Fake.open }, &.{}));
        try t.expectEqual(@as(usize, if (reject) 2 else 1), fake.attempts);
    }
}
