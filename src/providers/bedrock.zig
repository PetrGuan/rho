//! Bedrock Converse JSON bodies and decoded event-stream payloads.
//! Pi ai/src/api/bedrock-converse-stream.ts (MIT, Earendil Inc.).
const std = @import("std");
const msg = @import("../protocol/message.zig");
const wire = @import("../protocol/wire.zig");
const limits = @import("../limits.zig");
const common = @import("replay_common.zig");
const Builder = @import("block_stream.zig").Builder;
const Cancel = @import("../platform.zig").Cancel;
const raw = common.raw;
const eq = common.eq;
const Blocks = common.Blocks;
const Bytes = []const u8;
const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const api = "bedrock-converse-stream";
const Frame = struct { role: enum { user, assistant }, content: []const wire.Raw };
const Prefix = [64]u8;
const Hash = std.crypto.hash.sha2.Sha256;

fn fingerprint(hash: Hash) Prefix {
    var snapshot = hash;
    var digest: [32]u8 = undefined;
    snapshot.final(&digest);
    return std.fmt.bytesToHex(digest, .lower);
}

pub const Decoder = struct {
    builder: Builder,
    message: msg.Message,
    bytes: usize = 0,
    sealed: bool = false,

    pub fn init(a: Allocator, opts: Options, prefix: Prefix) !Decoder {
        return .{ .builder = .{ .arena = a }, .message = .{
            .role = .assistant,
            .model = opts.model,
            .provider = opts.provider,
            .api = api,
            .reasoningPrefix = try a.dupe(u8, &prefix),
            .stopReason = .pending,
        } };
    }
    pub fn partial(self: *const Decoder) msg.Message {
        var copy = self.message;
        copy.content = self.builder.blocks.items;
        copy.stopReason = .pending;
        return copy;
    }
    fn metadata(self: *Decoder, usage: Value) !void {
        const input = try wire.number(usage, "inputTokens") orelse 0;
        const output = try wire.number(usage, "outputTokens") orelse 0;
        var hour: ?u64 = null;
        if (wire.field(usage, "cacheDetails")) |details| {
            if (details != .array) return error.InvalidUsage;
            hour = 0;
            for (details.array.items) |detail| if (eq(try wire.str(detail, "ttl") orelse "", "1h")) {
                hour = try std.math.add(u64, hour.?, try wire.number(detail, "inputTokens") orelse 0);
            };
        }
        self.message.usage = .{
            .input = input,
            .output = output,
            .cacheRead = try wire.number(usage, "cacheReadInputTokens") orelse 0,
            .cacheWrite = try wire.number(usage, "cacheWriteInputTokens") orelse 0,
            .cacheWrite1h = hour,
            .totalTokens = try wire.number(usage, "totalTokens") orelse try std.math.add(u64, input, output),
        };
    }
    pub fn feed(self: *Decoder, bytes: Bytes) !void {
        if (self.sealed) return error.StreamClosed;
        errdefer self.sealed = true;
        try limits.check(self.bytes, bytes.len, limits.max.record);
        self.bytes += bytes.len;
        var scratch = std.heap.ArenaAllocator.init(std.heap.c_allocator);
        defer scratch.deinit();
        const a = scratch.allocator();
        const event = try wire.parse(a, bytes);
        if (event != .object or event.object.count() != 1) return error.InvalidBedrockEvent;
        const tag = event.object.keys()[0];
        const v = event.object.values()[0];
        if (eq(tag, "metadata")) return self.metadata(wire.field(v, "usage") orelse return);
        if (self.message.stopReason != .pending) return error.StreamClosed;
        if (eq(tag, "messageStart")) return;
        if (eq(tag, "messageStop")) {
            const reason = try wire.str(v, "stopReason") orelse return error.InvalidFinishReason;
            self.message.rawStopReason = try self.builder.arena.dupe(u8, reason);
            self.message.stopReason = if (eq(reason, "tool_use")) .toolUse else if (eq(reason, "max_tokens")) .length else if (eq(reason, "end_turn") or eq(reason, "stop_sequence")) .stop else .@"error";
            return;
        }
        const index = try wire.number(v, "contentBlockIndex") orelse return error.InvalidBedrockEvent;
        if (eq(tag, "contentBlockStart")) {
            const start = wire.field(v, "start") orelse return error.InvalidBedrockEvent;
            if (wire.field(start, "toolUse")) |call| {
                _ = try self.builder.tool(index, try wire.str(call, "toolUseId") orelse return error.InvalidToolId, try wire.str(call, "name") orelse return error.InvalidToolCall);
            }
            return;
        }
        if (eq(tag, "contentBlockStop")) return self.builder.close(self.builder.find(index) orelse return error.MissingBlock);
        if (!eq(tag, "contentBlockDelta")) return error.InvalidBedrockEvent;
        const delta = wire.field(v, "delta") orelse return error.InvalidBedrockEvent;
        if (delta != .object or delta.object.count() != 1) return error.InvalidBedrockEvent;
        if (wire.field(delta, "toolUse")) |tool| {
            const slot = self.builder.find(index) orelse return error.MissingBlock;
            return self.builder.append(slot, .arguments, try wire.str(tool, "input") orelse return error.InvalidToolArguments);
        }
        if (try wire.str(delta, "text")) |s| {
            const slot = self.builder.find(index) orelse try self.builder.add(index, .{ .text = "" });
            return self.builder.append(slot, .text, s);
        }
        const thought = wire.field(delta, "reasoningContent") orelse return error.InvalidBedrockEvent;
        const slot = self.builder.find(index) orelse try self.builder.add(index, .{ .thinking = .{ .thinking = "" } });
        if (try wire.str(thought, "text")) |s| try self.builder.append(slot, .thinking, s);
        if (try wire.str(thought, "signature")) |s| try self.builder.append(slot, .signature, s);
        if (try wire.str(thought, "redactedContent")) |data| {
            const decoder = std.base64.standard.Decoder;
            const chunk = try a.alloc(u8, try decoder.calcSizeForSlice(data));
            try decoder.decode(chunk, data);
            try self.builder.append(slot, .redacted, chunk);
        }
    }
    pub fn finish(self: *Decoder) !msg.Message {
        if (self.sealed) return error.StreamClosed;
        self.sealed = true;
        const reason = self.message.stopReason.?;
        if (reason == .pending) return error.MissingTerminalResponse;
        try self.builder.finish(reason, true);
        self.message.content = self.builder.blocks.items;
        return self.message;
    }
};

pub const Options = struct {
    model: Bytes,
    provider: Bytes = "amazon-bedrock",
    name: Bytes = "",
    images: msg.ImageProjection = .enabled,
    resize: ?msg.ImageLimits = .{},
    cache: enum { none, short, long } = .none,
    supports_cache: ?bool = null,
    supports_reasoning_replay: bool = true,
    supports_strict: bool = false,
    strict: []const common.Strict = &.{},

    fn contains(self: Options, word: Bytes) bool {
        return std.ascii.findIgnoreCase(self.model, word) != null or std.ascii.findIgnoreCase(self.name, word) != null;
    }
    fn claude(self: Options) bool {
        return self.contains("claude");
    }
    fn caching(self: Options) bool {
        if (self.cache == .none) return false;
        if (self.supports_cache) |allowed| return allowed;
        if (!self.claude()) return false;
        for ([_]Bytes{ "opus-5", "sonnet-5", "haiku-5", "fable-5", "-4-", "claude-3-7-sonnet", "claude-3-5-haiku" }) |tag| if (self.contains(tag)) return true;
        return false;
    }
};
pub const Prepared = struct { body: Bytes, prefix: Prefix, preferred: bool };

fn text(a: Allocator, s: Bytes) !wire.Raw {
    return raw(a, .{ .text = s });
}
fn image(a: Allocator, item: msg.Image) !wire.Raw {
    const format = std.mem.cutPrefix(u8, item.mimeType, "image/") orelse return error.InvalidImage;
    return raw(a, .{ .image = .{ .format = format, .source = .{ .bytes = item.data } } });
}
fn stripEmptyKeys(value: *Value) void {
    switch (value.*) {
        .object => |*obj| {
            _ = obj.orderedRemove("");
            for (obj.values()) |*child| stripEmptyKeys(child);
        },
        .array => |array| for (array.items) |*child| stripEmptyKeys(child),
        else => {},
    }
}
fn toolInput(a: Allocator, args: Bytes) !wire.Raw {
    try wire.validate(a, args, limits.max.frame);
    var parsed = try std.json.parseFromSliceLeaky(Value, a, args, .{ .parse_numbers = false });
    if (parsed != .object) return error.InvalidToolArguments;
    stripEmptyKeys(&parsed);
    return raw(a, parsed);
}
fn redacted(a: Allocator, encoded: Bytes) !?wire.Raw {
    const decoder = std.base64.standard.Decoder;
    const n = decoder.calcSizeForSlice(encoded) catch return null;
    if (n == 0 or n > limits.max.frame) return null;
    const bytes = try a.alloc(u8, n);
    decoder.decode(bytes, encoded) catch return null;
    return try raw(a, .{ .reasoningContent = .{ .redactedContent = encoded } });
}
fn reasoning(a: Allocator, opts: Options, m: msg.Message, thought: msg.Thought, prefix: Prefix) !?wire.Raw {
    if (!opts.supports_reasoning_replay or opts.contains("kimi-k3")) return null;
    const same = eq(m.provider orelse "", opts.provider) and eq(m.api orelse "", api) and
        eq(m.model orelse "", opts.model) and m.responseModel == null;
    const bound = same and eq(m.reasoningPrefix orelse "", &prefix);
    if (thought.redacted == true) {
        if (!bound) return null;
        return redacted(a, thought.thinkingSignature orelse return null);
    }
    if (!try common.nonblank(thought.thinking)) return null;
    if (!same) return try text(a, thought.thinking);
    const signature = if (opts.claude() and bound) thought.thinkingSignature else null;
    if (opts.claude() and !try common.nonblank(signature orelse "")) return try text(a, thought.thinking);
    return try raw(a, .{ .reasoningContent = .{ .reasoningText = .{ .text = thought.thinking, .signature = signature } } });
}

const Projection = struct {
    a: Allocator,
    opts: Options,
    batch: common.Batch = .{},
    messages: std.ArrayList(Frame) = .empty,
    results: Blocks = .empty,
    after: Blocks = .empty,
    budget: usize = limits.max.record - limits.max.frame,

    fn result(self: *Projection, m: msg.Message) !void {
        const a = self.a;
        const call = try self.batch.answer(m) orelse return;
        const split = m.isError == true and self.opts.claude();
        var parts: Blocks = .empty;
        var caption = false;
        var previous = false;
        for (try common.projected(a, self.opts, m, &self.budget)) |part| switch (part) {
            .text => |s| {
                if (!try common.nonblank(s)) continue;
                try parts.append(a, try text(a, s));
                previous = false;
            },
            .image => |img| {
                if (!split) {
                    try parts.append(a, try image(a, img));
                    continue;
                }
                if (!caption) {
                    try self.after.append(a, try text(a, try a.print("Images from the error result of tool call {s} ({s}):", .{ call.id, call.name })));
                    caption = true;
                }
                if (!previous) try parts.append(a, try text(a, "(image attached after the tool results)"));
                previous = true;
                try self.after.append(a, try image(a, img));
            },
            else => return error.InvalidToolResult,
        };
        if (parts.items.len == 0) try parts.append(a, try text(a, "<empty>"));
        try self.results.append(a, try raw(a, .{ .toolResult = .{
            .toolUseId = call.id,
            .content = parts.items,
            .status = if (m.isError == true) @as(Bytes, "error") else "success",
        } }));
        if (self.batch.remaining != 0) return;
        try self.results.appendSlice(a, self.after.items);
        try self.messages.append(a, .{ .role = .user, .content = self.results.items });
        self.results = .empty;
        self.after.clearRetainingCapacity();
    }

    fn turn(self: *Projection, m: msg.Message, prefix: Prefix) !void {
        const a = self.a;
        if (m.role == .system) return;
        if (m.role == .toolResult) return self.result(m);
        try self.batch.boundary();
        var parts: Blocks = .empty;
        if (m.role == .assistant) {
            if (m.stopReason == .aborted or m.stopReason == .@"error") return;
            for (m.content) |part| switch (part) {
                .text, .signed_text => if (try common.nonblank(part.visibleText().?)) try parts.append(a, try text(a, part.visibleText().?)),
                .thinking => |thought| if (try reasoning(a, self.opts, m, thought, prefix)) |r| try parts.append(a, r),
                .call => |call| {
                    if (m.stopReason == .length) {
                        try self.batch.skip(a, call.id);
                        continue;
                    }
                    if (m.stopReason != .toolUse or call.argumentsError != null) return error.InvalidToolCall;
                    const id = try self.batch.add(a, call);
                    try parts.append(a, try raw(a, .{ .toolUse = .{ .toolUseId = id, .name = call.name, .input = try toolInput(a, call.arguments.bytes) } }));
                },
                else => return error.InvalidAssistantBlock,
            };
            if (parts.items.len != 0) try self.messages.append(a, .{ .role = .assistant, .content = parts.items });
        } else {
            if (m.summary) |s| if (try common.nonblank(s)) try parts.append(a, try text(a, s));
            for (try common.projected(a, self.opts, m, &self.budget)) |part| switch (part) {
                .text => |s| if (try common.nonblank(s)) try parts.append(a, try text(a, s)),
                .image => |img| try parts.append(a, try image(a, img)),
                else => return error.InvalidUserBlock,
            };
            if (parts.items.len == 0) try parts.append(a, try text(a, "<empty>"));
            try self.messages.append(a, .{ .role = .user, .content = parts.items });
        }
    }
};

pub fn request(a: Allocator, opts: Options, history: []const msg.Entry, downgrade: bool) !Prepared {
    var system: Blocks = .empty;
    for (history) |entry| {
        if (entry.hidden or entry.message.role != .system) continue;
        for (entry.message.content) |b| {
            const s = b.visibleText() orelse return error.InvalidSystemBlock;
            if (try common.nonblank(s)) try system.append(a, try text(a, s));
        }
    }
    var preferred = false;
    var tools: Blocks = .empty;
    for ((try msg.replay(a, history)).items) |decl| {
        var strict: ?bool = null;
        for (opts.strict) |rule| {
            if (!eq(rule.name, decl.name)) continue;
            if (rule.policy == .require and !opts.supports_strict) return error.StrictUnavailable;
            if (opts.supports_strict and (rule.policy == .require or !downgrade)) {
                strict = true;
                if (rule.policy == .prefer) preferred = true;
            }
            break;
        }
        try tools.append(a, try raw(a, .{ .toolSpec = .{ .name = decl.name, .description = decl.description, .inputSchema = .{ .json = try common.object(a, decl.parameters) }, .strict = strict } }));
    }
    const cache = if (opts.caching()) try raw(a, .{ .cachePoint = .{ .type = "default", .ttl = if (opts.cache == .long) @as(?Bytes, "1h") else null } }) else null;
    if (cache) |point| if (system.items.len > 0) try system.append(a, point);
    const config = if (tools.items.len != 0) try raw(a, .{ .tools = tools.items }) else null;
    // The last-user cache marker moves on every turn. Bind its policy once,
    // then hash each projected frame before applying that positional marker.
    const header = try raw(a, .{ .modelId = opts.model, .system = system.items, .toolConfig = config, .cache = cache });
    var hash = Hash.init(.{});
    hash.update(header.bytes);
    var p = Projection{ .a = a, .opts = opts };
    for (history) |entry| {
        if (entry.hidden or entry.detached_result) continue;
        const start = p.messages.items.len;
        try p.turn(entry.message, fingerprint(hash));
        for (p.messages.items[start..]) |frame| hash.update((try raw(a, frame)).bytes);
    }
    try p.batch.boundary();
    if (cache) |point| if (p.messages.items.len != 0) {
        const last = &p.messages.items[p.messages.items.len - 1];
        if (last.role == .user) last.content = try std.mem.concat(a, wire.Raw, &.{ last.content, &.{point} });
    };
    return .{ .body = (try raw(a, .{
        .modelId = opts.model,
        .system = if (system.items.len > 0) system.items else null,
        .messages = p.messages.items,
        .toolConfig = config,
    })).bytes, .prefix = fingerprint(hash), .preferred = preferred };
}

/// Only the typed pre-stream rejection may retry. No catch around read or callbacks.
pub fn run(a: Allocator, opts: Options, history: []const msg.Entry, transport: @import("anthropic.zig").Transport, cancel: *const Cancel) !msg.Message {
    for ([_]bool{ false, true }) |downgrade| {
        try cancel.check();
        var scratch = std.heap.ArenaAllocator.init(std.heap.c_allocator);
        defer scratch.deinit();
        const prepared = try request(scratch.allocator(), opts, history, downgrade);
        try cancel.check();
        switch (try transport.open(transport.ctx, prepared.body, cancel)) {
            .sse => |reader| {
                reader.close(reader.ctx);
                return error.UnsupportedBedrockFraming;
            },
            .accepted => |stream| {
                defer stream.close(stream.ctx);
                try cancel.check();
                var answer = try stream.read(stream.ctx, a, cancel);
                try cancel.check();
                answer.reasoningPrefix = try a.dupe(u8, &prepared.prefix);
                return answer;
            },
            .rejected => |failure| {
                try cancel.check();
                if (downgrade or !prepared.preferred or failure.status != 400 or !eq(failure.category, "ValidationException") or !common.strictLimit(failure.message)) return error.BedrockRejected;
            },
        }
    }
    unreachable;
}
