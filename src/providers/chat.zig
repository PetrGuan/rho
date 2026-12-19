//! Chat Completions wire adapter. Transport and test replay feed the same decoder.
// Based on Pi's packages/ai/src/api/openai-completions.ts (MIT, Earendil Inc.).
const std = @import("std");
const msg = @import("../protocol/message.zig");
const events = @import("../protocol/events.zig");
const wire = @import("../protocol/wire.zig");
const limits = @import("../limits.zig");
const os = @import("../platform.zig");
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
const Value = std.json.Value;

const Function = struct { name: Bytes, arguments: Bytes };
const RequestCall = struct { id: Bytes, type: enum { function } = .function, function: Function };
const Input = struct { type: enum { text, image_url }, text: ?Bytes = null, image_url: ?struct { url: Bytes } = null };
const RequestMessage = struct {
    role: enum { system, user, assistant, tool },
    content: wire.Raw,
    tool_call_id: ?Bytes = null,
    tool_calls: ?[]const RequestCall = null,
    reasoning_content: ?Bytes = null,
};
const RequestTool = struct { type: enum { function } = .function, function: msg.Declaration };

pub const Model = struct {
    id: Bytes,
    provider: Bytes = "local",
    thinking: Bytes = "off",
    require_finish: bool = true,
};

/// The request, including its tool declarations, is a projection; the source entries are not mutated.
pub fn request(arena: Allocator, model: Model, history: []const msg.Entry) !Bytes {
    const active = try msg.replay(arena, history);
    const tools = try arena.alloc(RequestTool, active.items.len);
    for (tools, active.items) |*t, d| t.* = .{ .function = d };
    var messages: std.ArrayList(RequestMessage) = .empty;
    var system: std.ArrayList(u8) = .empty;
    for (history) |entry| {
        const m = entry.message;
        switch (m.role) {
            .system => for (m.content) |b| {
                if (b != .text or b.text.len == 0) continue;
                if (system.items.len != 0) try system.appendSlice(arena, "\n\n");
                try system.appendSlice(arena, b.text);
            },
            .user, .custom => {
                var parts: std.ArrayList(Input) = .empty;
                for (m.content) |b| switch (b) {
                    .text => |t| try parts.append(arena, .{ .type = .text, .text = t }),
                    .image => |image| try parts.append(arena, .{ .type = .image_url, .image_url = .{ .url = try std.fmt.allocPrint(arena, "data:{s};base64,{s}", .{ image.mimeType, image.data }) } }),
                    else => return error.InvalidUserBlock,
                };
                try messages.append(arena, .{ .role = .user, .content = .{ .bytes = try wire.encode(arena, parts.items) } });
            },
            .assistant => {
                if (m.stopReason == .@"error" or m.stopReason == .aborted) continue;
                var text: std.ArrayList(u8) = .empty;
                var reasoning: std.ArrayList(u8) = .empty;
                var calls: std.ArrayList(RequestCall) = .empty;
                for (m.content) |b| switch (b) {
                    .text => |t| try text.appendSlice(arena, t),
                    .thinking => |t| if (std.mem.eql(u8, model.id, m.model orelse "") and std.mem.eql(u8, model.provider, m.provider orelse "")) {
                        try reasoning.appendSlice(arena, t);
                    },
                    .call => |c| if (m.stopReason == .toolUse) try calls.append(arena, .{ .id = c.id, .function = .{ .name = c.name, .arguments = c.arguments.bytes } }),
                    .image => return error.InvalidAssistantBlock,
                };
                try messages.append(arena, .{
                    .role = .assistant,
                    .content = .{ .bytes = if (text.items.len == 0) "null" else try wire.encode(arena, text.items) },
                    .tool_calls = if (calls.items.len > 0) calls.items else null,
                    .reasoning_content = if (reasoning.items.len > 0) reasoning.items else null,
                });
            },
            .toolResult => {
                var text: std.ArrayList(u8) = .empty;
                for (m.content) |b| if (b == .text) try text.appendSlice(arena, b.text);
                try messages.append(arena, .{ .role = .tool, .tool_call_id = m.toolCallId, .content = .{ .bytes = try wire.encode(arena, text.items) } });
            },
        }
    }
    if (system.items.len != 0) try messages.insert(arena, 0, .{ .role = .system, .content = .{ .bytes = try wire.encode(arena, system.items) } });
    const encoded = try wire.encode(arena, .{
        .model = model.id,
        .messages = messages.items,
        .stream = true,
        .stream_options = .{ .include_usage = true },
        .reasoning_effort = if (std.mem.eql(u8, model.thinking, "off")) null else @as(?Bytes, model.thinking),
        .tools = if (tools.len == 0) null else @as(?[]const RequestTool, tools),
    });
    try limits.check(0, encoded.len, limits.max.record);
    return encoded;
}

const Part = struct {
    slot: ?usize = null,
    bytes: std.ArrayList(u8) = .empty,
};

/// Lives for one request. Only finish() can expose executable calls.
pub const Decoder = struct {
    arena: Allocator,
    scratch: Allocator,
    sink: events.Sink,
    model: Model,
    framer: wire.Framer,
    blocks: std.ArrayList(msg.Block) = .empty,
    parts: std.ArrayList(Part) = .empty,
    started: bool = false,
    closed: bool = false,
    usage: msg.Usage = .{},
    raw: ?Bytes = null,
    response_id: ?Bytes = null,
    timestamp: i64,
    bytes: usize = 0,
    tool_count: usize = 0,

    pub fn init(arena: Allocator, scratch: Allocator, sink: events.Sink, model: Model) Decoder {
        return .{ .arena = arena, .scratch = scratch, .sink = sink, .model = model, .framer = .{ .allocator = scratch, .kind = .sse }, .timestamp = os.nowMs(.REALTIME) };
    }
    pub fn deinit(self: *Decoder) void {
        self.framer.deinit();
    }
    pub fn feed(self: *Decoder, bytes: Bytes) !void {
        try limits.check(self.bytes, bytes.len, limits.max.record);
        self.bytes += bytes.len;
        try self.framer.feed(bytes, self);
    }
    pub fn start(self: *Decoder) !void {
        if (self.started) return;
        self.started = true;
        var m = self.snapshot(.pending);
        m.thinkingLevel = null;
        try self.sink.emit(.{ .type = .message_start, .message = m });
    }
    pub fn snapshot(self: *Decoder, reason: msg.Stop) msg.Message {
        return .{ .role = .assistant, .content = self.blocks.items, .api = "openai-completions", .provider = self.model.provider, .model = self.model.id, .timestamp = self.timestamp, .stopReason = reason, .rawStopReason = self.raw, .usage = self.usage, .responseId = self.response_id, .thinkingLevel = self.model.thinking };
    }
    fn update(self: *Decoder, d: events.Delta) !void {
        try self.sink.update(self.usage, d, self.blocks.items);
    }
    fn add(self: *Decoder, block: msg.Block, slot: ?usize) !usize {
        const i = self.blocks.items.len;
        try limits.check(i, 1, limits.max.blocks);
        try self.blocks.append(self.arena, block);
        try self.parts.append(self.arena, .{ .slot = slot });
        try self.update(.{ .type = switch (block) {
            .call => .toolcall_start,
            .text => .text_start,
            .thinking => .thinking_start,
            .image => unreachable,
        }, .contentIndex = i });
        return i;
    }
    fn prose(self: *Decoder, thinking: bool, value: ?Bytes) !void {
        const s = value orelse return;
        if (s.len == 0) return;
        const tag: std.meta.Tag(msg.Block) = if (thinking) .thinking else .text;
        const n = self.blocks.items.len;
        const i = if (n != 0 and self.blocks.items[n - 1] == tag) n - 1 else try self.add(if (thinking) .{ .thinking = "" } else .{ .text = "" }, null);
        const buf = &self.parts.items[i].bytes;
        try limits.append(self.arena, buf, s, limits.max.frame);
        self.blocks.items[i] = if (thinking) .{ .thinking = buf.items } else .{ .text = buf.items };
        try self.update(.{ .type = if (thinking) .thinking_delta else .text_delta, .contentIndex = i, .delta = s });
    }
    fn tool(self: *Decoder, item: Value) !void {
        const slot = (try wire.number(item, "index")) orelse return error.MissingToolIndex;
        if (slot >= limits.max.blocks) return error.InvalidToolIndex;
        const id = try wire.str(item, "id");
        if (try wire.str(item, "type")) |t| if (!std.mem.eql(u8, t, "function")) return error.InvalidToolType;
        const function = wire.field(item, "function") orelse return error.MissingFunction;
        if (function != .object) return error.InvalidFunction;
        const name = try wire.str(function, "name");
        var index: ?usize = null;
        for (self.parts.items, 0..) |part, j| {
            if (part.slot == null) continue;
            const call = self.blocks.items[j].call;
            if (part.slot.? == slot) {
                if (id != null and !std.mem.eql(u8, call.id, id.?)) return error.ConflictingToolId;
                if (name != null and !std.mem.eql(u8, call.name, name.?)) return error.ConflictingToolName;
                index = j;
            } else if (id != null and std.mem.eql(u8, call.id, id.?)) return error.DuplicateToolId;
        }
        if (index == null) {
            const ident = id orelse return error.MissingToolId;
            const label = name orelse return error.MissingToolName;
            if (ident.len == 0 or label.len == 0) return error.InvalidTool;
            index = try self.add(.{ .call = .{ .id = try self.arena.dupe(u8, ident), .name = try self.arena.dupe(u8, label), .arguments = .{ .bytes = "{}" } } }, slot);
            self.tool_count += 1;
        }
        if (try wire.str(function, "arguments")) |args| {
            if (args.len == 0) return;
            try limits.append(self.arena, &self.parts.items[index.?].bytes, args, limits.max.frame);
            try self.update(.{ .type = .toolcall_delta, .contentIndex = index.?, .delta = args });
        }
    }

    pub fn onFrame(self: *Decoder, event: Bytes, data: Bytes) !void {
        if (self.closed) return error.DataAfterDone;
        if (std.mem.eql(u8, event, "error")) return error.ProviderError;
        if (data.len == 0) return;
        if (std.mem.eql(u8, data, "[DONE]")) {
            self.closed = true;
            return;
        }
        var pool = std.heap.ArenaAllocator.init(self.scratch);
        defer pool.deinit();
        const packet = try wire.parse(pool.allocator(), data);
        if (wire.field(packet, "error")) |err| if (err != .null) return error.ProviderError;
        try self.start();
        if (self.response_id == null) if (try wire.str(packet, "id")) |v| {
            self.response_id = try self.arena.dupe(u8, v);
        };
        if (wire.field(packet, "usage")) |u| if (u != .null) {
            if (u != .object) return error.InvalidUsage;
            const prompt = (try wire.number(u, "prompt_tokens")) orelse 0;
            const details = wire.field(u, "prompt_tokens_details") orelse Value.null;
            const reads = (try wire.number(details, "cached_tokens")) orelse (try wire.number(u, "prompt_cache_hit_tokens")) orelse (try wire.number(u, "cached_tokens")) orelse 0;
            const writes = (try wire.number(details, "cache_write_tokens")) orelse (try wire.number(u, "cache_write_tokens")) orelse 0;
            const out = (try wire.number(u, "completion_tokens")) orelse 0;
            self.usage = .{
                .input = prompt -| reads -| writes,
                .output = out,
                .cacheRead = reads,
                .cacheWrite = writes,
                .totalTokens = (try wire.number(u, "total_tokens")) orelse prompt +| out,
                .reasoning = (try wire.number(wire.field(u, "completion_tokens_details") orelse Value.null, "reasoning_tokens")) orelse 0,
            };
        };
        const choices = wire.field(packet, "choices") orelse return error.MissingChoices;
        if (choices != .array or choices.array.items.len > 1) return error.InvalidChoices;
        if (choices.array.items.len == 0) return;
        if (self.raw != null) return error.DataAfterFinish;
        const choice = choices.array.items[0];
        if (((try wire.number(choice, "index")) orelse 0) != 0) return error.InvalidChoices;
        if (wire.field(choice, "delta")) |d| {
            if (d != .object) return error.InvalidDelta;
            try self.prose(true, (try wire.str(d, "reasoning_content")) orelse try wire.str(d, "reasoning"));
            try self.prose(false, try wire.str(d, "content"));
            if (wire.field(d, "tool_calls")) |calls| if (calls != .null) {
                if (calls != .array) return error.InvalidTool;
                for (calls.array.items) |c| try self.tool(c);
            };
        }
        if (try wire.str(choice, "finish_reason")) |reason| self.raw = try self.arena.dupe(u8, reason);
    }

    pub fn finish(self: *Decoder) !msg.Message {
        try self.framer.end(self);
        if (!self.started) return error.EmptyResponse;
        const reason = self.raw orelse if (!self.model.require_finish and self.closed)
            (if (self.tool_count == 0) @as(Bytes, "stop") else "tool_calls")
        else {
            // Finish visible fragments for the UI even when the transport dropped the response.
            try self.endBlocks(false);
            return error.IncompleteStream;
        };
        const stop: msg.Stop = if (std.mem.eql(u8, reason, "length"))
            .length
        else if (std.mem.eql(u8, reason, "tool_calls") and self.tool_count > 0)
            .toolUse
        else if (std.mem.eql(u8, reason, "stop") and self.tool_count == 0)
            .stop
        else
            return error.InvalidFinishReason;
        // Never turn a salvaged preview into executable input. Validate every slot first.
        var positions: [limits.max.blocks]usize = undefined;
        var n: usize = 0;
        for (self.blocks.items, self.parts.items, 0..) |*block, part, i| {
            if (block.* != .call) continue;
            if (part.slot.? >= self.tool_count) return error.MissingToolIndex;
            positions[n] = i;
            n += 1;
            if (stop == .length) {
                block.call.argumentsError = "output truncated";
                continue;
            }
            var pool = std.heap.ArenaAllocator.init(self.scratch);
            defer pool.deinit();
            const obj = try wire.parse(pool.allocator(), part.bytes.items);
            if (obj != .object) return error.InvalidArguments;
            block.call.arguments.bytes = part.bytes.items;
        }
        try self.endBlocks(true);
        // Streaming indices stay stable through toolcall_end. The completed message, history
        // and execution batch all use the provider's slot order, leaving prose in place.
        for (positions[0..n], 0..) |i, slot| {
            while (self.parts.items[i].slot.? != slot) {
                const j = positions[self.parts.items[i].slot.?];
                std.mem.swap(msg.Block, &self.blocks.items[i], &self.blocks.items[j]);
                std.mem.swap(Part, &self.parts.items[i], &self.parts.items[j]);
            }
        }
        return self.snapshot(stop);
    }

    fn endBlocks(self: *Decoder, include_calls: bool) !void {
        for (self.blocks.items, 0..) |b, i| switch (b) {
            .text => |s| try self.update(.{ .type = .text_end, .contentIndex = i, .content = s }),
            .thinking => |s| try self.update(.{ .type = .thinking_end, .contentIndex = i, .content = s }),
            .call => |c| if (include_calls) try self.update(.{ .type = .toolcall_end, .contentIndex = i, .toolCall = c }),
            .image => unreachable,
        };
    }
};
