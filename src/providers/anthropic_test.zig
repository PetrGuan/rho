const std = @import("std");
const t = std.testing;
const msg = @import("../protocol/message.zig");
const wire = @import("../protocol/wire.zig");
const os = @import("../platform.zig");
const api = @import("anthropic.zig");
const Bytes = []const u8;
const Value = std.json.Value;
const png = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGMQMgkDAAD4AJ3MaiF4AAAAAElFTkSuQmCC";
const image = msg.Block{ .image = .{ .data = png, .mimeType = "image/png" } };
const options = api.Options{ .model = "local-fixture", .mid_system = true, .inline_tools = true };
const preferred = msg.Declaration{ .name = "read", .description = "Read", .parameters = .{ .bytes = "{\"type\":\"object\"}" } };
const required = msg.Declaration{ .name = "other", .description = "Other", .parameters = .{ .bytes = "{\"type\":\"object\"}" } };
fn call(id: Bytes) msg.Block {
    return .{ .call = .{ .id = id, .name = "read", .arguments = .{ .bytes = "{}" } } };
}
fn field(v: Value, key: Bytes) Value {
    return wire.field(v, key).?;
}
fn name(v: Value) Bytes {
    return field(v, "type").string;
}

const stream_start =
    \\event: message_start
    \\data: {"type":"message_start","message":{"id":"msg_fake","model":"local-fixture","usage":{"input_tokens":5,"cache_read_input_tokens":3}}}
    \\
    \\data: {"type":"content_block_start","index":0,"content_block":{"type":"thinking","thinking":"why","signature":"a"}}
    \\
    \\data: {"type":"content_block_delta","index":0,"delta":{"type":"signature_delta","signature":"b"}}
    \\
    \\data: {"type":"content_block_stop","index":0}
    \\
    \\data: {"type":"content_block_start","index":1,"content_block":{"type":"tool_use","id":"a","name":"Read","input":{}}}
    \\
    \\data: {"type":"content_block_delta","index":1,"delta":{"type":"input_json_delta","partial_json":"{\"path\":"}}
    \\
    \\data: {"type":"content_block_delta","index":1,"delta":{"type":"input_json_delta","partial_json":"\"ok\"}"}}
    \\
    \\data: {"type":"content_block_stop","index":1}
    \\
    \\data: {"type":"message_delta","delta":{"stop_reason":"tool_use"},"usage":{"output_tokens":2}}
    \\
    \\
;

test "Messages requires message_stop, restores tool names and replays the complete signature" {
    var pool = std.heap.ArenaAllocator.init(t.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var opts = options;
    opts.cache = true;
    opts.aliases = &.{.{ .local = "read", .remote = "Read" }};
    var dropped = api.Decoder.init(a, opts);
    defer dropped.deinit();
    try dropped.feed(stream_start);
    try t.expectError(error.MissingMessageStop, dropped.finish());
    var d = api.Decoder.init(a, opts);
    defer d.deinit();
    const all = stream_start ++ "data: {\"type\":\"message_stop\"}\n\n";
    for (0..all.len) |i| try d.feed(all[i..][0..1]);
    const m = try d.finish();
    try t.expect(m.stopReason == .toolUse and m.usage.?.totalTokens == 10);
    try t.expectEqualStrings("read", m.content[1].call.name);
    try t.expectEqualStrings("{\"path\":\"ok\"}", m.content[1].call.arguments.bytes);
    var h = msg.History{};
    defer h.deinit(t.allocator);
    _ = try h.append(t.allocator, .{ .role = .system, .toolsAdded = &.{preferred} });
    _ = try h.append(t.allocator, m);
    _ = try h.append(t.allocator, .{ .role = .toolResult, .toolCallId = "a", .toolName = "read", .content = &.{.{ .text = "ok" }} });
    const body = try api.request(a, opts, h.entries.items);
    try t.expectEqual(2, std.mem.count(u8, body, "\"name\":\"Read\""));
    try t.expect(std.mem.find(u8, body, "\"signature\":\"ab\"") != null and std.mem.find(u8, body, "cache_control") != null);
    h.entries.items[1].message.responseModel = "fallback";
    try t.expect(std.mem.find(u8, try api.request(a, opts, h.entries.items), "\"signature\"") == null);
    var cut = api.Decoder.init(a, opts);
    defer cut.deinit();
    try cut.feed(all[0 .. all.len - 1]);
    try t.expectError(error.IncompleteSseFrame, cut.finish());
    opts.aliases = &.{ .{ .local = "old", .remote = "Read" }, .{ .local = "new", .remote = "Read" } };
    try t.expectError(error.AmbiguousToolName, api.request(a, opts, &.{}));
}

test "system updates cannot split parallel results and only error images follow the result group" {
    var pool = std.heap.ArenaAllocator.init(t.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var h: msg.History = .{};
    defer h.deinit(t.allocator);
    _ = try h.append(t.allocator, .{ .role = .system, .toolsAdded = &.{preferred} });
    _ = try h.append(t.allocator, .{ .role = .user, .content = &.{.{ .text = "start" }} });
    _ = try h.append(t.allocator, .{ .role = .assistant, .content = &.{ call("a|item"), call("b"), call("c") }, .stopReason = .toolUse });
    _ = try h.append(t.allocator, .{ .role = .system, .content = &.{.{ .text = "update" }} });
    _ = try h.append(t.allocator, .{ .role = .toolResult, .toolCallId = "a|item", .isError = true, .content = &.{ .{ .text = "before" }, image, image, .{ .text = "after" } } });
    _ = try h.append(t.allocator, .{ .role = .system, .toolsAdded = &.{required} });
    _ = try h.append(t.allocator, .{ .role = .toolResult, .toolCallId = "b", .content = &.{ .{ .text = "\u{0085}" }, image } });
    _ = try h.append(t.allocator, .{ .role = .toolResult, .toolCallId = "c", .isError = true, .content = &.{.{ .text = "plain" }} });
    const body = try wire.parse(a, try api.request(a, options, h.entries.items));
    const messages = field(body, "messages").array.items;
    try t.expectEqual(5, messages.len);
    try t.expectEqualStrings("assistant", field(messages[1], "role").string);
    try t.expectEqualStrings("user", field(messages[2], "role").string);
    try t.expectEqualStrings("system", field(messages[3], "role").string);
    try t.expectEqualStrings("tool_addition", name(field(messages[4], "content").array.items[0]));
    const blocks = field(messages[2], "content").array.items;
    try t.expectEqual(6, blocks.len);
    for (blocks[0..3]) |result| try t.expectEqualStrings("tool_result", name(result));
    try t.expectEqualStrings("a_item", field(blocks[0], "tool_use_id").string);
    try t.expectEqualStrings("before\n(image attached after the tool results)\nafter", field(blocks[0], "content").string);
    try t.expectEqualStrings("(see attached image)", field(field(blocks[1], "content").array.items[0], "text").string);
    try t.expectEqualStrings("image", name(field(blocks[1], "content").array.items[1]));
    try t.expectEqualStrings("plain", field(blocks[2], "content").string);
    try t.expectEqualStrings("text", name(blocks[3]));
    for (blocks[4..]) |block| try t.expectEqualStrings("image", name(block));
    try t.expect(h.entries.items[4].message.content[1] == .image);
}

test "whitespace-only blocks and empty turns are omitted without trimming other text" {
    var pool = std.heap.ArenaAllocator.init(t.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var h: msg.History = .{};
    defer h.deinit(t.allocator);
    _ = try h.append(t.allocator, .{ .role = .user, .content = &.{ .{ .text = " \t" }, .{ .text = "\u{0085}" }, .{ .text = " query " } } });
    _ = try h.append(t.allocator, .{ .role = .assistant, .stopReason = .stop, .content = &.{.{ .text = "\n\u{3000}" }} });
    const body = try wire.parse(a, try api.request(a, options, h.entries.items));
    const messages = field(body, "messages").array.items;
    try t.expectEqual(1, messages.len);
    const parts = field(messages[0], "content").array.items;
    try t.expectEqual(1, parts.len);
    try t.expectEqualStrings(" query ", field(parts[0], "text").string);
}

test "no initial active tool uses the current list without a deferred placeholder" {
    var pool = std.heap.ArenaAllocator.init(t.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var h: msg.History = .{};
    defer h.deinit(t.allocator);
    _ = try h.append(t.allocator, .{ .role = .system });
    _ = try h.append(t.allocator, .{ .role = .user, .content = &.{.{ .text = "query" }} });
    _ = try h.append(t.allocator, .{ .role = .system, .toolsAdded = &.{preferred} });
    const body = try wire.parse(a, try api.request(a, options, h.entries.items));
    const tools = field(body, "tools").array.items;
    try t.expectEqual(1, tools.len);
    try t.expectEqualStrings("read", field(tools[0], "name").string);
    try t.expect(wire.field(tools[0], "defer_loading") == null);
    _ = try h.append(t.allocator, .{ .role = .assistant, .content = &.{ call("a/b"), call("a_b") }, .stopReason = .toolUse });
    try t.expectError(error.ToolIdCollision, api.request(a, options, h.entries.items));
}

test "truncated calls and their own results are skipped but text and orphan checks survive" {
    var pool = std.heap.ArenaAllocator.init(t.allocator);
    defer pool.deinit();
    var h: msg.History = .{};
    defer h.deinit(t.allocator);
    _ = try h.append(t.allocator, .{ .role = .assistant, .stopReason = .length, .content = &.{ .{ .text = "preserved" }, call("cut") } });
    _ = try h.append(t.allocator, .{ .role = .toolResult, .toolCallId = "cut", .content = &.{.{ .text = "discarded" }} });
    _ = try h.append(t.allocator, .{ .role = .user, .content = &.{.{ .text = "again" }} });
    const body = try api.request(pool.allocator(), options, h.entries.items);
    try t.expect(std.mem.find(u8, body, "preserved") != null and std.mem.find(u8, body, "discarded") == null);
    _ = try h.append(t.allocator, .{ .role = .toolResult, .toolCallId = "orphan" });
    try t.expectError(error.OrphanToolResult, api.request(pool.allocator(), options, h.entries.items));
}

const Fake = struct {
    behavior: enum { reject, started, hook, cancel, thread, fallback, replaced } = .reject,
    attempts: usize = 0,
    closes: usize = 0,
    cancel: os.Cancel = .{},
    fn transport(self: *Fake) api.Transport {
        return .{ .ctx = self, .open = open };
    }
    fn open(ctx: *anyopaque, body: Bytes, _: *const os.Cancel) !api.Open {
        const self: *Fake = @ptrCast(@alignCast(ctx));
        self.attempts += 1;
        var pool = std.heap.ArenaAllocator.init(t.allocator);
        defer pool.deinit();
        const parsed = try wire.parse(pool.allocator(), body);
        if (self.behavior == .thread or self.behavior == .fallback or self.behavior == .replaced) {
            const thread = field(parsed, "thread");
            if (self.behavior == .thread and self.attempts == 2) {
                try t.expectEqualStrings("continue", name(thread));
                try t.expectEqualStrings("r1", field(thread, "previous_message_id").string);
                try t.expectEqual(1, field(parsed, "messages").array.items.len);
                return .{ .rejected = .{ .status = 400, .category = "invalid_request_error", .code = "thread_not_found", .message = "gone" } };
            }
            try t.expectEqualStrings("create", name(thread));
        } else {
            const tools = field(parsed, "tools").array.items;
            try t.expect((wire.field(tools[0], "strict") != null) == (self.attempts == 1));
            try t.expect(field(tools[1], "strict").bool);
            if (self.behavior == .hook) return error.StrictToolLimit;
            if (self.behavior == .cancel) self.cancel.stop();
            if (self.behavior != .started and self.attempts == 1) return .{ .rejected = .{
                .status = 400,
                .category = "invalid_request_error",
                .message = "Too many strict tools (32)",
            } };
        }
        return .{ .accepted = .{ .ctx = self, .read = read, .close = close } };
    }
    fn read(ctx: *anyopaque, _: std.mem.Allocator, _: *const os.Cancel) !msg.Message {
        const self: *Fake = @ptrCast(@alignCast(ctx));
        if (self.behavior == .started) return error.StrictToolLimit;
        return .{
            .role = .assistant,
            .model = options.model,
            .provider = options.provider,
            .api = "anthropic-messages",
            .responseId = "r1",
            .responseModel = if (self.behavior == .fallback) "other" else null,
            .content = &.{.{ .text = "answer" }},
            .stopReason = .stop,
        };
    }
    fn close(ctx: *anyopaque) void {
        const self: *Fake = @ptrCast(@alignCast(ctx));
        self.closes += 1;
    }
};

test "only a typed pre-stream limit rejection retries preferred sampling, never required tools" {
    var h: msg.History = .{};
    defer h.deinit(t.allocator);
    _ = try h.append(t.allocator, .{ .role = .system, .toolsAdded = &.{ preferred, required } });
    _ = try h.append(t.allocator, .{ .role = .user, .content = &.{.{ .text = "query" }} });
    var opts = options;
    opts.strict = &.{ .{ .name = "read", .policy = .prefer }, .{ .name = "other", .policy = .require } };
    for (0..4) |i| {
        var fake = Fake{ .behavior = switch (i) {
            0 => .reject,
            1 => .started,
            2 => .hook,
            else => .cancel,
        } };
        var session: api.Session = .{};
        defer session.deinit();
        const result = api.run(t.allocator, opts, h.entries.items, &session, fake.transport(), &fake.cancel);
        if (i == 0) {
            _ = try result;
            try t.expect(fake.attempts == 2 and fake.closes == 1);
            fake.attempts = 0;
            opts.model = "different-model";
            _ = try api.run(t.allocator, opts, h.entries.items, &session, fake.transport(), &fake.cancel);
            try t.expectEqual(2, fake.attempts);
        } else {
            if (i == 3) try t.expectError(error.Aborted, result) else try t.expectError(error.StrictToolLimit, result);
            try t.expect(fake.attempts == 1 and fake.closes == @intFromBool(i == 1));
        }
    }
}

test "continuation is scoped to the exact prefix, consumed once and never recorded for a fallback model" {
    for (0..3) |i| {
        var fake = Fake{ .behavior = switch (i) {
            0 => .thread,
            1 => .fallback,
            else => .replaced,
        } };
        var h: msg.History = .{};
        defer h.deinit(t.allocator);
        var state: api.Session = .{};
        defer state.deinit();
        var opts = options;
        opts.threads = true;
        _ = try h.append(t.allocator, .{ .role = .user, .content = &.{.{ .text = "one" }} });
        var reply = try api.run(t.allocator, opts, h.entries.items, &state, fake.transport(), &fake.cancel);
        if (i == 2) reply.responseId = "other-id";
        _ = try h.append(t.allocator, reply);
        _ = try h.append(t.allocator, .{ .role = .user, .content = &.{.{ .text = "two" }} });
        _ = try api.run(t.allocator, opts, h.entries.items, &state, fake.transport(), &fake.cancel);
        try t.expectEqual(@as(usize, if (i == 0) 3 else 2), fake.attempts);
        try t.expectEqual(2, fake.closes);
    }
}
