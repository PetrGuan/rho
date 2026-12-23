//! Pi agent/src/proxy.ts (MIT, Earendil Inc.). Each data line is a separate event.
const std = @import("std");
const msg = @import("../protocol/message.zig");
const wire = @import("../protocol/wire.zig");
const limits = @import("../limits.zig");
const Builder = @import("block_stream.zig").Builder;
const https = @import("https.zig");
const Cancel = @import("../platform.zig").Cancel;
const eq = @import("replay_common.zig").eq;
const Bytes = []const u8;
const Allocator = std.mem.Allocator;
const Value = std.json.Value;

pub const Reader = struct {
    ctx: *anyopaque,
    next: *const fn (*anyopaque, *const Cancel) anyerror!?Bytes,
    /// Close the reader and unregister any cancellation listener.
    close: *const fn (*anyopaque) void,
    update: ?*const fn (*anyopaque, Bytes, msg.Message) anyerror!void = null,
};
pub const Model = struct { id: Bytes, provider: Bytes, api: Bytes };
pub const Options = struct {
    temperature: ?f64 = null,
    samplingParams: ?wire.Raw = null,
    maxTokens: ?u32 = null,
    reasoning: ?Bytes = null,
    cacheRetention: ?Bytes = null,
    sessionId: ?Bytes = null,
    disableContinuation: ?bool = null,
    headers: ?wire.Raw = null,
    metadata: ?wire.Raw = null,
    transport: ?Bytes = null,
    thinkingBudgets: ?wire.Raw = null,
    maxRetryDelayMs: ?u32 = null,
};

pub const Local = struct {
    transport: https.Transport,
    cancel: *const Cancel = &.{},
    /// Called with the opened reader's context, just like run().
    update: @FieldType(Reader, "update") = null,
};

fn aborted(model: Model) msg.Message {
    return .{ .role = .assistant, .provider = model.provider, .model = model.id, .api = model.api, .stopReason = .aborted, .errorMessage = "Request aborted by user" };
}

/// Credentials and local callback state live in Local, not in Options.
pub fn send(a: Allocator, base_url: Bytes, model: Model, context: Bytes, options: Options, local: Local) !msg.Message {
    const cancel = local.cancel;
    if (cancel.stopped()) return aborted(model);
    const url = try a.print("{s}/api/stream", .{try https.base(base_url)});
    var scratch = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    defer scratch.deinit();
    const temp = scratch.allocator();
    const transcript = try wire.parseLimited(temp, context, limits.max.record);
    if ((wire.field(transcript, "messages") orelse Value.null) != .array) return error.InvalidProxyContext;
    if (options.temperature) |n| if (!std.math.isFinite(n)) return error.InvalidProxyOption;
    inline for (.{ "samplingParams", "headers", "metadata", "thinkingBudgets" }) |key| {
        if (@field(options, key)) |v| {
            const value = try wire.parse(temp, v.bytes);
            if (value != .object) return error.InvalidProxyOption;
            if (comptime eq(key, "headers")) {
                for (value.object.keys(), value.object.values()) |name, item| {
                    if (item != .string or std.mem.findAny(u8, item.string, "\r\n\x00") != null) return error.InvalidProxyOption;
                    for ([_]Bytes{ "x-title", "openai-intent", "copilot-vision-request", "x-initiator", "anthropic-version", "anthropic-beta" }) |allowed| {
                        if (std.ascii.eqlIgnoreCase(name, allowed)) break;
                    } else return error.LocalProxyHeader;
                }
            }
        }
    }
    const body = try @import("replay_common.zig").raw(a, .{ .model = model, .context = wire.Raw{ .bytes = context }, .options = options });
    if (cancel.stopped()) return aborted(model);
    const reader = local.transport.open(local.transport.ctx, .{ .method = .POST, .url = url, .body = body.bytes, .content_type = "application/json" }, cancel) catch |err| {
        if (err != error.Aborted and !cancel.stopped()) return err;
        return aborted(model);
    };
    return run(a, model, .{ .ctx = reader.ctx, .next = reader.next, .close = reader.close, .update = local.update }, cancel);
}
const Event = enum { start, text_start, text_delta, text_end, thinking_start, thinking_delta, thinking_end, toolcall_start, toolcall_delta, toolcall_end, done, @"error" };

const Stream = struct {
    b: Builder,
    message: msg.Message,
    reader: Reader,
    cancel: *const Cancel,
    terminal: bool = false,

    fn own(self: *Stream, doc: Value, key: Bytes) !?Bytes {
        return try self.b.arena.dupe(u8, try wire.str(doc, key) orelse return null);
    }
    fn endCall(self: *Stream, scratch: Allocator, slot: *Builder.Slot, doc: Value, line: Bytes) !void {
        const block = &self.b.blocks.items[slot.index];
        if (block.* != .call) return error.BlockKindMismatch;
        const end = wire.field(doc, "toolCall") orelse return error.MissingToolCall;
        if (end != .object or !eq(try wire.str(end, "type") orelse "toolCall", "toolCall")) return error.InvalidToolCall;
        const call = &block.call;
        inline for (.{ "id", "name" }) |key| {
            const field = &@field(call, key);
            if (try self.own(end, key)) |value| {
                if (field.len != 0 and !eq(field.*, value)) return error.ToolIdentityChanged;
                field.* = value;
            }
            if (field.len == 0 or field.len > 1024) return error.InvalidToolCall;
        }
        for (self.b.blocks.items, 0..) |other, i| {
            if (i != slot.index and other == .call and eq(call.id, other.call.id)) return error.DuplicateToolId;
        }
        if (wire.field(end, "arguments")) |args| {
            if (args != .object) return error.InvalidToolArguments;
            const Row = struct { toolCall: struct { arguments: wire.Span } };
            const row = try std.json.parseFromSliceLeaky(Row, scratch, line, .{ .ignore_unknown_fields = true });
            slot.data.clearRetainingCapacity();
            try self.b.append(slot, .arguments, row.toolCall.arguments.bytes);
        }
        call.namespace = try self.own(end, "namespace");
        call.thoughtSignature = try self.own(end, "thoughtSignature");
        call.argumentsError = try self.own(end, "argumentsError");
        try self.b.close(slot);
    }
    fn blockEvent(self: *Stream, scratch: Allocator, event: Event, doc: Value, line: Bytes) !void {
        const i = try wire.number(doc, "contentIndex") orelse return error.MissingBlock;
        if (i >= limits.max.blocks) return error.InvalidBlockIndex;
        const b = &self.b;
        if (event == .text_start or event == .thinking_start or event == .toolcall_start) {
            if (i != b.blocks.items.len) return error.InvalidBlockIndex;
            _ = switch (event) {
                .text_start => try b.add(i, .{ .text = "" }),
                .thinking_start => try b.add(i, .{ .thinking = .{ .thinking = "" } }),
                .toolcall_start => try b.add(i, .{ .call = .{
                    .id = try self.own(doc, "id") orelse "",
                    .name = try self.own(doc, "toolName") orelse "",
                    .arguments = .{ .bytes = "{}" },
                } }),
                else => unreachable,
            };
            return;
        }
        const slot = b.find(i) orelse return error.MissingBlock;
        if (slot.closed) return error.BlockClosed;
        const block = &b.blocks.items[slot.index];
        switch (event) {
            .text_delta, .thinking_delta, .toolcall_delta => try b.append(slot, switch (event) {
                .text_delta => .text,
                .thinking_delta => .thinking,
                else => .arguments,
            }, try wire.str(doc, "delta") orelse return error.InvalidDelta),
            .toolcall_end => try self.endCall(scratch, slot, doc, line),
            .text_end, .thinking_end => {
                const signature = try self.own(doc, "contentSignature");
                if (event == .text_end) {
                    if (block.* != .text) return error.BlockKindMismatch;
                    if (signature) |s| block.* = .{ .signed_text = .{ .text = block.text, .textSignature = s } };
                } else {
                    if (block.* != .thinking) return error.BlockKindMismatch;
                    block.thinking.thinkingSignature = signature;
                }
                try b.close(slot);
            },
            else => unreachable,
        }
    }
    pub fn onFrame(self: *Stream, _: Bytes, line: Bytes) !void {
        try self.cancel.check();
        const data = std.mem.trim(u8, std.mem.cutPrefix(u8, line, "data: ") orelse return, " \t\r");
        if (data.len == 0) return;
        var pool = std.heap.ArenaAllocator.init(std.heap.c_allocator);
        defer pool.deinit();
        const scratch = pool.allocator();
        const doc = try wire.parse(scratch, data);
        const event = std.meta.stringToEnum(Event, try wire.str(doc, "type") orelse "") orelse return error.InvalidProxyEvent;
        switch (event) {
            .done, .@"error" => {
                const reason = std.meta.stringToEnum(msg.Stop, try wire.str(doc, "reason") orelse "") orelse return error.InvalidFinishReason;
                if (reason == .pending or (event == .done) != (reason == .stop or reason == .length or reason == .toolUse)) return error.InvalidFinishReason;
                if (wire.field(doc, "usage")) |u| self.message.usage = try msg.Usage.parse(u);
                self.message.providerThinkingLevel = try self.own(doc, "providerThinkingLevel");
                if (event == .@"error") self.message.errorMessage = try self.own(doc, "errorMessage") orelse "Proxy request failed";
                var final = self.b;
                final.blocks = try final.blocks.clone(final.arena);
                try final.finish(reason, true);
                self.message.stopReason = reason;
                self.message.content = final.blocks.items;
                self.terminal = true;
                return error.TerminalReceived;
            },
            .start => {},
            else => try self.blockEvent(scratch, event, doc, data),
        }
        self.message.content = self.b.blocks.items;
        if (self.reader.update) |update| try update(self.reader.ctx, data, self.message);
    }
    fn receive(self: *Stream) !void {
        var framer = wire.Framer{ .kind = .jsonl, .allocator = std.heap.c_allocator };
        defer framer.deinit();
        var bytes: usize = 0;
        while (true) {
            try self.cancel.check();
            const chunk = try self.reader.next(self.reader.ctx, self.cancel) orelse break;
            try self.cancel.check();
            const n = @min(chunk.len, limits.max.record - bytes);
            bytes += n;
            try framer.feed(chunk[0..n], self);
            if (n != chunk.len) return error.LimitExceeded;
        }
        try self.cancel.check();
        try framer.end(self);
        return error.IncompleteProxyStream;
    }
};

/// Takes ownership of the open reader. Even a failed stream settles to a message.
pub fn run(arena: Allocator, model: Model, reader: Reader, cancel: *const Cancel) msg.Message {
    defer reader.close(reader.ctx);
    var stream = Stream{
        .b = .{ .arena = arena },
        .reader = reader,
        .cancel = cancel,
        .message = .{ .role = .assistant, .api = model.api, .provider = model.provider, .model = model.id, .stopReason = .pending },
    };
    stream.receive() catch |err| {
        if (!stream.terminal) {
            const cancelled = cancel.stopped() or err == error.Aborted;
            stream.message.stopReason = if (cancelled) .aborted else .@"error";
            stream.message.errorMessage = if (cancelled) "Request aborted by user" else if (err == error.IncompleteProxyStream) "Connection closed by proxy server before the response completed" else @errorName(err);
            stream.message.content = stream.b.blocks.items;
        }
    };
    return stream.message;
}

const Fixture = struct {
    bytes: Bytes,
    closed: usize = 0,
    abort: ?*Cancel = null,

    fn next(ctx: *anyopaque, _: *const Cancel) !?Bytes {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        if (self.abort) |signal| signal.stop();
        if (self.bytes.len == 0) return null;
        defer self.bytes = self.bytes[1..];
        return self.bytes[0..1];
    }
    fn close(ctx: *anyopaque) void {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        self.closed += 1;
    }
    fn read(self: *@This(), a: Allocator) msg.Message {
        return run(a, .{ .id = "model", .provider = "mock", .api = "mock" }, .{ .ctx = self, .next = next, .close = close }, self.abort orelse &.{});
    }
};

test "proxy request serializes only remote options and never opens for local authorization headers" {
    const t = std.testing;
    var pool = std.heap.ArenaAllocator.init(t.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const Mock = struct {
        fn open(ctx: *anyopaque, request: https.Request, _: *const Cancel) !https.Reader {
            try t.expectEqualStrings("https://proxy.invalid/api/stream", request.url);
            try t.expect(request.method == .POST);
            try t.expect(std.mem.find(u8, request.body, "\"context\":{\"messages\":[]}") != null);
            try t.expect(std.mem.find(u8, request.body, "\"options\":{\"maxTokens\":8,\"disableContinuation\":false}") != null);
            return .{ .ctx = ctx, .next = Fixture.next, .close = Fixture.close };
        }
    };
    var f = Fixture{ .bytes = "data: {\"type\":\"done\",\"reason\":\"stop\"}" };
    const transport = https.Transport{ .ctx = &f, .open = Mock.open };
    const model = Model{ .id = "m", .provider = "mock", .api = "mock" };
    const base = "https://proxy.invalid/";
    const context = "{\"messages\":[]}";
    var cancel = Cancel{};
    cancel.stop();
    try t.expect((try send(a, base, model, context, .{}, .{ .transport = transport, .cancel = &cancel })).stopReason == .aborted);
    for ([_]Bytes{ "Authorization", "api-key", "X-Goog-Api-Key", "unknown" }) |key| {
        const headers = try a.print("{{\"{s}\":\"not-sent\"}}", .{key});
        try t.expectError(error.LocalProxyHeader, send(a, base, model, context, .{ .headers = .{ .bytes = headers } }, .{ .transport = transport }));
    }
    const m = try send(a, base, model, context, .{ .maxTokens = 8, .disableContinuation = false }, .{ .transport = transport });
    try t.expect(m.stopReason == .stop and f.closed == 1);
}

test "one byte at a time: interleaved arguments, end-only namespace, terminal line without LF" {
    const t = std.testing;
    var pool = std.heap.ArenaAllocator.init(t.allocator);
    defer pool.deinit();
    var f = Fixture{ .bytes =
        \\data: {"type":"toolcall_start","contentIndex":0,"id":"a","toolName":""}
        \\data: {"type":"toolcall_start","contentIndex":1,"id":"b","toolName":"read"}
        \\data: {"type":"toolcall_delta","contentIndex":0,"delta":"{\"x\":"}
        \\data: {"type":"toolcall_delta","contentIndex":1,"delta":"{}"}
        \\data: {"type":"toolcall_delta","contentIndex":0,"delta":"1}"}
        \\data: {"type":"toolcall_end","contentIndex":1,"toolCall":{"arguments":{"k":"好"}}}
        \\data: {"type":"toolcall_end","contentIndex":0,"toolCall":{"name":"read","namespace":"dynamic_tools"}}
        \\data: {"type":"done","reason":"toolUse","providerThinkingLevel":"high","usage":{"totalTokens":12}}
    };
    const m = f.read(pool.allocator());
    try t.expect(m.stopReason == .toolUse and m.usage.?.totalTokens == 12 and f.closed == 1);
    try t.expectEqualStrings("high", m.providerThinkingLevel.?);
    try t.expectEqualStrings("dynamic_tools", m.content[0].call.namespace.?);
    try t.expectEqualStrings("read", m.content[0].call.name);
    try t.expectEqualStrings("{\"x\":1}", m.content[0].call.arguments.bytes);
    try t.expectEqualStrings("{\"k\":\"好\"}", m.content[1].call.arguments.bytes);
}
test "EOF and cancellation both settle and release the reader" {
    const t = std.testing;
    var pool = std.heap.ArenaAllocator.init(t.allocator);
    defer pool.deinit();
    for ([_]bool{ false, true }) |abort| {
        var signal = Cancel{};
        var f = Fixture{ .bytes = "data: {\"type\":\"start\"}\n", .abort = if (abort) &signal else null };
        const m = f.read(pool.allocator());
        try t.expectEqual(if (abort) msg.Stop.aborted else msg.Stop.@"error", m.stopReason.?);
        try t.expect(f.closed == 1 and m.errorMessage != null);
    }
}
