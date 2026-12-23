const std = @import("std");
const t = std.testing;
const matrix = @import("compatibility.zig");
const msg = @import("../protocol/message.zig");
const ops = @import("operations.zig");
const Bytes = []const u8;

fn replay(a: std.mem.Allocator, provider: Bytes, protocol: matrix.Protocol) !msg.Message {
    const call =
        \\data: {"choices":[{"delta":{"tool_calls":[{"index":0,"id":"abc123456","function":{"name":"read","arguments":"{}"}}]},"finish_reason":"tool_calls"}]}
        \\
        \\
    ;
    switch (protocol) {
        .@"openai-completions" => {
            var d = @import("chat.zig").Decoder.init(a, t.allocator, .{}, .{ .provider = provider, .id = "fixture" });
            defer d.deinit();
            try d.feed(call);
            return d.finish();
        },
        .@"mistral-conversations" => {
            var d = @import("mistral.zig").Decoder.init(a, t.allocator, .{ .provider = provider, .model = "fixture" });
            defer d.deinit();
            try d.feed(call);
            return d.finish();
        },
        .@"openai-responses" => {
            var d = @import("responses.zig").Decoder{ .arena = a, .options = .{ .provider = provider, .model = "fixture" } };
            _ = try d.feed(
                \\{"type":"response.output_item.done","output_index":0,"item":{"id":"fc_a","type":"function_call","name":"read","call_id":"a","arguments":"{}"}}
            );
            _ = try d.feed(
                \\{"type":"response.completed","response":{"status":"completed"}}
            );
            return d.finish();
        },
        .@"anthropic-messages" => {
            var d = @import("anthropic.zig").Decoder.init(a, .{ .provider = provider, .model = "fixture" });
            defer d.deinit();
            try d.feed(
                \\data: {"type":"message_start","message":{"id":"m","content":[]}}
                \\
                \\data: {"type":"content_block_start","index":0,"content_block":{"type":"tool_use","id":"a","name":"read","input":{}}}
                \\
                \\data: {"type":"content_block_stop","index":0}
                \\
                \\data: {"type":"message_delta","delta":{"stop_reason":"tool_use"}}
                \\
                \\data: {"type":"message_stop"}
                \\
                \\
            );
            return d.finish();
        },
        .@"google-generative-ai" => {
            var d = @import("google.zig").native.Decoder.init(a, .{ .api = .generative, .provider = provider, .model = "fixture" });
            defer d.deinit();
            try d.feed("data: {\"candidates\":[{\"content\":{\"parts\":[{\"functionCall\":{\"name\":\"read\",\"args\":{}}}]},\"finishReason\":\"STOP\"}]}\n\n");
            return d.finish();
        },
        .@"bedrock-converse-stream" => {
            const bedrock = @import("bedrock.zig");
            const opts = bedrock.Options{ .provider = provider, .model = "fixture" };
            const req = try bedrock.request(a, opts, &.{}, false);
            var d = try bedrock.Decoder.init(a, opts, req.prefix);
            try d.feed("{\"contentBlockStart\":{\"contentBlockIndex\":0,\"start\":{\"toolUse\":{\"name\":\"read\",\"toolUseId\":\"a\"}}}}");
            try d.feed("{\"contentBlockDelta\":{\"contentBlockIndex\":0,\"delta\":{\"toolUse\":{\"input\":\"{}\"}}}}");
            try d.feed("{\"contentBlockStop\":{\"contentBlockIndex\":0}}");
            try d.feed("{\"messageStop\":{\"stopReason\":\"tool_use\"}}");
            return d.finish();
        },
        else => return error.WrongApiType,
    }
}

test "each catalog mapping replays its own protocol or explicitly refuses the unavailable operation" {
    for (std.enums.values(matrix.Provider)) |provider| {
        for (matrix.profile(provider).protocols) |protocol| {
            var pool = std.heap.ArenaAllocator.init(t.allocator);
            defer pool.deinit();
            const a = pool.allocator();
            const row = ops.Model{ .id = "fixture", .type = protocol.kind(), .api = @tagName(protocol) };
            if (row.type == .classifier) {
                try t.expectError(error.UnsupportedModelAdapter, matrix.codec(provider, row));
                continue;
            }
            const selected = try matrix.codec(provider, row);
            if (row.type == .image) {
                const Stub = struct {
                    fn send(_: *anyopaque, _: std.mem.Allocator, api: ops.Api, _: Bytes) !Bytes {
                        return switch (api) {
                            .@"openrouter-images" => "{\"data\":[]}",
                            .@"openrouter-chat-images" => "{\"choices\":[{\"finish_reason\":\"content_filter\"}]}",
                            else => error.UnexpectedProtocol,
                        };
                    }
                };
                var ctx: u8 = 0;
                var registry = ops.Registry{};
                try registry.replace(a, &.{row});
                const expected: anyerror = if (selected == .@"openrouter-images") error.InvalidImageResponse else error.ProviderError;
                try t.expectError(expected, registry.generateImages(a, row, "fixture", .{ .ctx = &ctx, .send = Stub.send }));
                continue;
            }
            const answer = try replay(a, @tagName(provider), selected);
            try t.expectEqualStrings(@tagName(provider), answer.provider.?);
            try t.expectEqualStrings(row.api, answer.api.?);
            try t.expect(answer.stopReason == .toolUse and answer.content.len == 1);
            try t.expectEqualStrings("read", answer.content[0].call.name);
        }
    }
    try t.expectError(error.WrongApiType, matrix.codec(.openrouter, .{ .id = "fixture", .api = "openrouter-images" }));
    try t.expectError(error.ProtocolNotDeclared, matrix.codec(.meta, .{ .id = "fixture", .api = "openai-completions" }));
}
