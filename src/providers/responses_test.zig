const std = @import("std");
const t = std.testing;
const wire = @import("../protocol/wire.zig");
const responses = @import("responses.zig");
const codex = @import("codex.zig");
const os = @import("../platform.zig");
const Bytes = []const u8;

const added =
    \\{"type":"response.output_item.added","output_index":0,"item":{"type":"function_call","id":"fc_1","call_id":"call_1","name":"read","arguments":""}}
;
const arguments =
    \\{"type":"response.function_call_arguments.done","output_index":0,"item_id":"fc_1","arguments":"{\"path\":\"a\"}"}
;
const done =
    \\{"type":"response.output_item.done","output_index":0,"item":{"type":"function_call","id":"fc_1","call_id":"call_1","name":"read","status":"completed"}}
;
const completed =
    \\{"type":"response.completed","response":{"id":"resp_1","status":"completed","usage":{"input_tokens":20,"output_tokens":7,"input_tokens_details":{"cached_tokens":2,"cache_write_tokens":3}}}}
;
const incomplete =
    \\{"type":"response.incomplete","response":{"status":"incomplete","incomplete_details":{"reason":"max_output_tokens"}}}
;
const created =
    \\{"type":"response.created","response":{"id":"resp_1"}}
;

fn decoder(a: std.mem.Allocator) responses.Decoder {
    return .{ .arena = a, .options = .{ .model = "model", .grammar = &.{.{ .name = "code", .property = "source" }} } };
}

test "Responses, Codex and Azure routes replay completed tools and bind reasoning to the original route" {
    const msg = @import("../protocol/message.zig");
    const routes = responses.routes;
    var pool = std.heap.ArenaAllocator.init(t.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const cases = [_]routes.Options{
        .{ .model = "m", .endpoint = .{ .openai = "https://mock.invalid/v1/" }, .auth = .openai_key },
        .{ .model = "m", .endpoint = .{ .codex = "https://mock.invalid/codex" }, .auth = .codex_account },
        .{ .model = "m", .endpoint = .{ .azure = .{ .base_url = "https://mock.openai.azure.com/openai/", .mapping = &.{.{ .model = "m", .deployment = "mapped" }} } }, .auth = .azure_key },
    };
    const urls = [_]Bytes{ "https://mock.invalid/v1/responses", "https://mock.invalid/codex/responses", "https://mock.openai.azure.com/openai/v1/responses?api-version=v1" };
    for (cases, urls, 0..) |config, url, i| {
        var opts = config;
        opts.account_scope = "first";
        const first = try routes.prepare(a, opts, &.{});
        try t.expectEqualStrings(url, first.url);
        var d = responses.Decoder{ .arena = a, .options = first.decoder };
        _ = try d.feed(if (i == 0)
            \\{"type":"response.output_item.done","output_index":1,"item":{"type":"reasoning","id":"rs_1","summary":[],"encrypted_content":"original"}}
        else
            \\{"type":"response.output_item.done","output_index":1,"item":{"type":"reasoning","id":"rs_1","summary":[]}}
        );
        _ = try d.feed(done);
        _ = try d.feed(
            \\{"type":"response.completed","response":{"status":"completed","output":[{"type":"function_call","id":"fc_1","name":"read","call_id":"call_1","arguments":"{}"},{"type":"reasoning","id":"rs_1","encrypted_content":"terminal"}]}}
        );
        var h = msg.History{};
        defer h.deinit(t.allocator);
        _ = try h.append(t.allocator, try d.finish());
        _ = try h.append(t.allocator, .{ .role = .toolResult, .toolCallId = "call_1|fc_1", .content = &.{.{ .text = "ok" }} });
        const replay = try routes.prepare(a, opts, h.entries.items);
        try t.expect(std.mem.find(u8, replay.body, "function_call_output") != null);
        try t.expect(std.mem.find(u8, replay.body, if (i == 0) "\"original\"" else "\"terminal\"") != null);
        var wrong = opts;
        wrong.account_scope = "second";
        for ([_]routes.Options{ wrong, config }) |other| {
            const foreign = (try routes.prepare(a, other, h.entries.items)).body;
            try t.expect(std.mem.find(u8, foreign, "rs_1") == null and std.mem.find(u8, foreign, "fc_1") == null);
        }
        wrong.auth = if (i == 0) .codex_account else .openai_key;
        try t.expectError(error.WrongAccountRoute, routes.prepare(a, wrong, h.entries.items));
        if (i == 2) {
            try t.expectEqualStrings("mapped", (try wire.str(try wire.parse(a, replay.body), "model")).?);
            var changed = opts;
            changed.endpoint.azure.deployment = "override";
            const body = (try routes.prepare(a, changed, h.entries.items)).body;
            try t.expectEqualStrings("override", (try wire.str(try wire.parse(a, body), "model")).?);
            try t.expect(std.mem.find(u8, body, "encrypted_content\":\"terminal") == null and std.mem.find(u8, body, "fc_1") == null);
        }
    }
}

test "length backfills reasoning without dispatching tools; historical grammar survives replacement" {
    var pool = std.heap.ArenaAllocator.init(t.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var d = decoder(a);
    _ = try d.feed(added);
    const cut =
        \\{"type":"response.output_item.done","output_index":0,"item":{"type":"function_call","id":"fc_1","call_id":"call_1","name":"read","status":"incomplete","arguments":"{}"}}
    ;
    _ = try d.feed(cut);
    _ = try d.feed(
        \\{"type":"response.output_item.done","output_index":1,"item":{"type":"reasoning","id":"rs_a","summary":[]}}
    );
    _ = try d.feed(
        \\{"type":"response.incomplete","response":{"status":"incomplete","incomplete_details":{"reason":"max_output_tokens"},"output":[{"type":"reasoning","id":"rs_a","encrypted_content":"late"}]}}
    );
    const partial = try d.finish();
    try t.expect(partial.stopReason == .length and partial.content.len == 1);
    try t.expect(std.mem.find(u8, partial.content[0].thinking.thinkingSignature.?, "late") != null);
    d = decoder(a);
    _ = try d.feed(cut);
    try t.expectError(error.UnfinishedToolCall, d.feed(completed));
    d = decoder(a);
    _ = try d.feed(
        \\{"type":"response.output_item.done","output_index":0,"item":{"type":"custom_tool_call","id":"ctc_b","call_id":"b","name":"code","input":"original"}}
    );
    _ = try d.feed(completed);
    var h = @import("../protocol/message.zig").History{};
    defer h.deinit(t.allocator);
    _ = try h.append(t.allocator, try d.finish());
    _ = try h.append(t.allocator, .{ .role = .toolResult, .toolCallId = "b|ctc_b", .content = &.{.{ .text = "ok" }} });
    const body = (try responses.routes.prepare(a, .{ .model = "model", .auth = .openai_key, .endpoint = .{ .openai = "https://fake.invalid" }, .grammar = &.{.{ .name = "code", .property = "body" }} }, h.entries.items)).body;
    try t.expect(std.mem.find(u8, body, "custom_tool_call_output") != null and std.mem.find(u8, body, "\"input\":\"original\"") != null);
}

test "argument completion, item completion and terminal events are separate gates" {
    var pool = std.heap.ArenaAllocator.init(t.allocator);
    defer pool.deinit();
    var d = decoder(pool.allocator());
    _ = try d.feed(added);
    _ = try d.feed(arguments);
    try t.expectError(error.UnfinishedToolCall, d.feed(completed));
    try t.expectError(error.ResponseClosed, d.finish());
    d = decoder(pool.allocator());
    _ = try d.feed(added);
    _ = try d.feed(arguments);
    _ = try d.feed(done);
    try t.expectError(error.MissingTerminalResponse, d.finish());
    d = decoder(pool.allocator());
    try t.expectError(error.MissingToolOutputIndex, d.feed(
        \\{"type":"response.output_item.added","item":{"type":"function_call","id":"fc_1","call_id":"call_1","name":"read"}}
    ));
    d = decoder(pool.allocator());
    _ = try d.feed(added);
    try t.expectError(error.OutputIdentityMismatch, d.feed(
        \\{"type":"response.function_call_arguments.delta","item_id":"fc_2","output_index":0,"delta":"{}"}
    ));
}

test "a terminal tool list must agree with completed slots and absent custom input is not empty input" {
    var pool = std.heap.ArenaAllocator.init(t.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var d = decoder(a);
    _ = try d.feed(added);
    _ = try d.feed(arguments);
    _ = try d.feed(done);
    try t.expectError(error.UnfinishedToolCall, d.feed(
        \\{"type":"response.completed","response":{"status":"completed","output":[]}}
    ));
    const custom =
        \\{"type":"response.output_item.added","output_index":0,"item":{"type":"custom_tool_call","id":"ctc","call_id":"c","name":"code"}}
    ;
    d = decoder(a);
    _ = try d.feed(custom);
    _ = try d.feed(
        \\{"type":"response.output_item.done","output_index":0,"item":{"type":"custom_tool_call","id":"ctc","call_id":"c","name":"code"}}
    );
    try t.expectError(error.UnfinishedToolCall, d.feed(completed));
    d = decoder(a);
    _ = try d.feed(custom);
    _ = try d.feed(
        \\{"type":"response.custom_tool_call_input.delta","output_index":0,"delta":"preview"}
    );
    _ = try d.feed(
        \\{"type":"response.output_item.done","output_index":0,"item":{"type":"custom_tool_call","id":"ctc","call_id":"c","name":"code","input":""}}
    );
    _ = try d.feed(completed);
    try t.expectEqualStrings("{\"source\":\"\"}", (try d.finish()).content[0].call.arguments.bytes);
}

test "terminal output can confirm empty input but cannot stand in for item completion" {
    var pool = std.heap.ArenaAllocator.init(t.allocator);
    defer pool.deinit();
    const terminal =
        \\{"type":"response.completed","response":{"status":"completed","output":[{"type":"custom_tool_call","id":"ctc_1","call_id":"c","name":"code","input":""}]}}
    ;
    var d = decoder(pool.allocator());
    try t.expectError(error.UnfinishedToolCall, d.feed(terminal));
    d = decoder(pool.allocator());
    _ = try d.feed(
        \\{"type":"response.output_item.done","output_index":1,"item":{"type":"custom_tool_call","id":"ctc_1","call_id":"c","name":"code"}}
    );
    _ = try d.feed(terminal);
    try t.expectEqualStrings("{\"source\":\"\"}", (try d.finish()).content[0].call.arguments.bytes);
}

test "unindexed deltas cannot be guessed when several message slots are open" {
    var pool = std.heap.ArenaAllocator.init(t.allocator);
    defer pool.deinit();
    var d = decoder(pool.allocator());
    _ = try d.feed(
        \\{"type":"response.output_item.added","item":{"type":"message","id":"a"}}
    );
    _ = try d.feed(
        \\{"type":"response.output_item.added","output_index":1,"item":{"type":"message","id":"b"}}
    );
    try t.expectError(error.AmbiguousOutputItem, d.feed(
        \\{"type":"response.output_text.delta","delta":"ambiguous"}
    ));
}

test "interleaved custom input and function JSON replay with distinct completed IDs" {
    var pool = std.heap.ArenaAllocator.init(t.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var d = decoder(a);
    _ = try d.feed(
        \\{"type":"response.output_item.added","output_index":1,"item":{"type":"custom_tool_call","id":"ctc_2","name":"code","call_id":"call_2"}}
    );
    _ = try d.feed(added);
    _ = try d.feed(
        \\{"type":"response.custom_tool_call_input.delta","item_id":"ctc_2","output_index":1,"delta":"example"}
    );
    _ = try d.feed(arguments);
    _ = try d.feed(
        \\{"type":"response.output_item.done","output_index":1,"item":{"type":"custom_tool_call","id":"ctc_2","name":"code","call_id":"call_2"}}
    );
    _ = try d.feed(done);
    try t.expect(try d.feed(completed));
    const result = try d.finish();
    try t.expect(result.stopReason == .toolUse and result.content.len == 2);
    try t.expectEqual(15, result.usage.?.input);
    for (result.content, 0..) |block, i| {
        const custom = i == 1;
        const raw = try responses.replayCall(a, block.call, true, if (custom) "source" else null);
        const item = try wire.parse(a, raw);
        try t.expectEqualStrings(if (custom) "ctc_2" else "fc_1", (try wire.str(item, "id")).?);
        try t.expectEqualStrings("completed", (try wire.str(item, "status")).?);
        try t.expectEqualStrings(if (custom) "example" else "{\"path\":\"a\"}", (try wire.str(item, if (custom) "input" else "arguments")).?);
        const output = try wire.parse(a, try responses.replayResult(a, block.call.id, custom, "ok"));
        try t.expectEqualStrings(if (custom) "call_2" else "call_1", (try wire.str(output, "call_id")).?);
        try t.expectEqualStrings(if (custom) "custom_tool_call_output" else "function_call_output", (try wire.str(output, "type")).?);
    }
}

test "failed and incomplete responses keep the reason and never expose partial calls" {
    var pool = std.heap.ArenaAllocator.init(t.allocator);
    defer pool.deinit();
    for ([_]Bytes{
        incomplete,
        \\{"type":"response.incomplete","response":{"status":"incomplete","incomplete_details":{"reason":"content_filter"}}}
        ,
        \\{"type":"response.failed","response":{"status":"failed","error":{"code":"server_error","message":"boom"}}}
        ,
    }, 0..) |event, i| {
        var d = decoder(pool.allocator());
        _ = try d.feed(added);
        _ = try d.feed(event);
        const result = try d.finish();
        try t.expectEqual(0, result.content.len);
        try t.expect(result.stopReason == if (i == 0) @import("../protocol/message.zig").Stop.length else .@"error");
        try t.expectEqualStrings(([_]Bytes{ "incomplete.max_output_tokens", "incomplete.content_filter", "failed" })[i], result.rawStopReason.?);
        if (i == 2) try t.expectEqualStrings("server_error: boom", result.errorMessage.?);
    }
}

const Fake = struct {
    const Scenario = enum { eof, held, idle, started, rejected, callback, cancel, limit_then_lost, incomplete_held };
    scenario: Scenario,
    requests: usize = 0,
    reads: usize = 0,
    closed: usize = 0,
    starts: usize = 0,
    forwarded: usize = 0,
    current: codex.Attempt = undefined,
    cancel: os.Cancel = .{},

    fn open(ctx: *anyopaque, attempt: codex.Attempt, wait: codex.Wait) !codex.Reader {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        try wait.check();
        self.requests += 1;
        self.current = attempt;
        return .{ .ctx = self, .next = next, .close = close };
    }
    fn next(ctx: *anyopaque, _: codex.Wait) !?Bytes {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        self.reads += 1;
        if (!self.current.websocket) {
            if (self.scenario == .eof) return if (self.reads == 1) "data: " ++ completed else null;
            if (self.closed + 1 != self.reads) return error.UnexpectedRead;
            if (self.scenario == .incomplete_held) return "data: " ++ incomplete ++ "\n\n";
            return "data: " ++ completed ++ "\r\n\r\ndata: invalid\n\n";
        }
        return switch (self.scenario) {
            .idle => error.TransportTimeout,
            .started => if (self.reads == 1) created else error.TransportTimeout,
            .callback => completed,
            .cancel => blk: {
                self.cancel.stop();
                break :blk error.TransportDisconnected;
            },
            .rejected => "{\"type\":\"error\",\"error\":{\"code\":\"invalid_request\"}}",
            .limit_then_lost => switch (self.requests) {
                1 => "{\"type\":\"error\",\"error\":{\"code\":\"websocket_connection_limit_reached\"}}",
                2 => "{\"type\":\"error\",\"code\":\"previous_response_not_found\"}",
                else => if (self.current.continuation) error.BadContinuation else completed,
            },
            else => error.UnexpectedTransport,
        };
    }
    fn close(ctx: *anyopaque) void {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        self.closed += 1;
    }
    fn start(ctx: *anyopaque) !void {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        self.starts += 1;
    }
    fn event(ctx: *anyopaque, _: Bytes) !void {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        self.forwarded += 1;
        if (self.scenario == .callback) return error.TransportTimeout;
    }
    fn run(self: *@This(), a: std.mem.Allocator) !codex.Result {
        return codex.run(a, .{
            .model = "local-fixture",
            .mode = switch (self.scenario) {
                .eof, .held, .incomplete_held => .sse,
                else => .auto,
            },
            .continuation = self.scenario == .limit_then_lost,
            .cancel = &self.cancel,
            .listener = .{ .ctx = self, .start = start, .event = event },
        }, .{ .ctx = self, .open = open });
    }
};

test "Codex stops reading on a terminal SSE frame or flushes it at EOF; closes every attempt" {
    var pool = std.heap.ArenaAllocator.init(t.allocator);
    defer pool.deinit();
    for ([_]Fake.Scenario{ .eof, .held, .incomplete_held, .idle, .limit_then_lost }) |scenario| {
        var fake: Fake = .{ .scenario = scenario };
        const result = try fake.run(pool.allocator());
        try t.expect(result.message.stopReason == if (scenario == .incomplete_held) @import("../protocol/message.zig").Stop.length else .stop);
        try t.expectEqual(@as(usize, switch (scenario) {
            .idle => 2,
            .limit_then_lost => 3,
            else => 1,
        }), fake.requests);
        try t.expect(fake.closed == fake.requests and fake.starts == 1 and fake.forwarded == 1);
    }
}

test "unindexed Codex text remains valid and response.done seals the stream" {
    var pool = std.heap.ArenaAllocator.init(t.allocator);
    defer pool.deinit();
    var d = decoder(pool.allocator());
    d.options.codex = true;
    _ = try d.feed(
        \\{"type":"response.output_item.added","item":{"type":"message","id":"m","content":[]}}
    );
    _ = try d.feed(
        \\{"type":"response.output_text.delta","delta":"hello"}
    );
    _ = try d.feed(
        \\{"type":"response.done","response":{"status":"completed","end_turn":false}}
    );
    try t.expectEqualStrings("hello", (try d.finish()).content[0].text);
    try t.expect(d.end_turn == false);
    try t.expectError(error.ResponseClosed, d.feed(completed));
}

test "callbacks, cancellation, API errors and post-start timeouts cannot reopen another transport" {
    var pool = std.heap.ArenaAllocator.init(t.allocator);
    defer pool.deinit();
    for ([_]Fake.Scenario{ .started, .callback, .cancel, .rejected }) |scenario| {
        var fake: Fake = .{ .scenario = scenario };
        const result = fake.run(pool.allocator());
        switch (scenario) {
            .cancel => try t.expectError(error.Aborted, result),
            .rejected => try t.expect((try result).message.stopReason == .@"error"),
            else => try t.expectError(error.TransportTimeout, result),
        }
        try t.expect(fake.requests == 1 and fake.closed == 1 and fake.forwarded <= 1 and fake.starts <= 1);
    }
}
