//! Native Mistral chat SSE. Pi ai/src/api/mistral-conversations.ts (MIT, Earendil Inc.).
const std = @import("std");
const msg = @import("../protocol/message.zig");
const wire = @import("../protocol/wire.zig");
const limits = @import("../limits.zig");
const common = @import("replay_common.zig");
const Builder = @import("block_stream.zig").Builder;
const Cancel = @import("../platform.zig").Cancel;
const Clock = @import("../runtime.zig").Clock;
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
const Value = std.json.Value;
const eq = common.eq;
const raw = common.raw;
const api = "mistral-conversations";

pub const Options = struct {
    model: Bytes,
    provider: Bytes = "mistral",
    images: msg.ImageProjection = .enabled,
    resize: ?msg.ImageLimits = .{},
    supports_strict: bool = false,
    strict: []const common.Strict = &.{},
    header_ms: u32 = 60000,
    clock: Clock = .{},
    cancel: *const Cancel = &.{},
};

pub const Decoder = struct {
    builder: Builder,
    framer: wire.Framer,
    message: msg.Message,
    bytes: usize = 0,
    cached_tokens: u64 = 0,
    prompt_known: bool = false,
    output_known: bool = false,
    reported_total: bool = false,
    done: bool = false,
    sealed: bool = false,

    pub fn init(arena: Allocator, scratch: Allocator, opts: Options) Decoder {
        return .{
            .builder = .{ .arena = arena },
            .framer = .{ .allocator = scratch, .kind = .sse },
            .message = .{ .role = .assistant, .model = opts.model, .provider = opts.provider, .api = api, .stopReason = .pending },
        };
    }
    pub fn deinit(self: *Decoder) void {
        self.framer.deinit();
    }
    pub fn partial(self: *const Decoder) msg.Message {
        var m = self.message;
        m.content = self.builder.blocks.items;
        m.stopReason = .pending;
        return m;
    }
    pub fn feed(self: *Decoder, chunk: Bytes) !void {
        if (self.sealed) return error.StreamClosed;
        if (self.done) return;
        errdefer self.sealed = true;
        const n = @min(chunk.len, limits.max.record - self.bytes);
        self.bytes += n;
        self.framer.feed(chunk[0..n], self) catch |err| {
            if (err == error.TerminalReceived) return;
            return err;
        };
        if (n != chunk.len) return error.LimitExceeded;
    }

    fn prose(self: *Decoder, thinking: bool, text: Bytes) !void {
        // Empty GLM text between thinking fragments is not a transition.
        if (text.len == 0) return;
        const b = &self.builder;
        const n = b.blocks.items.len;
        const kind: std.meta.Tag(msg.Block) = if (thinking) .thinking else .text;
        const slot = if (n > 0 and b.blocks.items[n - 1] == kind)
            &b.slots.items[n - 1]
        else
            try b.add(limits.max.blocks + n, if (thinking) .{ .thinking = .{ .thinking = "" } } else .{ .text = "" });
        try b.append(slot, if (thinking) .thinking else .text, text);
    }
    fn content(self: *Decoder, value: Value) !void {
        if (value == .null) return;
        if (value == .string) return self.prose(false, value.string);
        if (value != .array) return error.InvalidDelta;
        for (value.array.items) |item| {
            if (item == .string) {
                try self.prose(false, item.string);
                continue;
            }
            const kind = try wire.str(item, "type") orelse return error.InvalidDelta;
            if (eq(kind, "text")) {
                try self.prose(false, try wire.str(item, "text") orelse "");
            } else if (eq(kind, "thinking")) {
                const parts = wire.field(item, "thinking") orelse continue;
                if (parts == .null) continue;
                if (parts != .array) return error.InvalidDelta;
                for (parts.array.items) |part| try self.prose(true, try wire.str(part, "text") orelse "");
            } else return error.InvalidDelta;
        }
    }
    const CallSpan = struct { function: struct { arguments: ?wire.Span = null } };
    const PacketSpans = struct { choices: []const struct { delta: struct { tool_calls: []const CallSpan } } };

    fn tool(self: *Decoder, item: Value, span: CallSpan) !void {
        const b = &self.builder;
        const index = try wire.number(item, "index");
        if (index) |i| if (i >= limits.max.blocks) return error.InvalidToolIndex;
        const supplied = try wire.str(item, "id") orelse "";
        const id = if (eq(supplied, "null")) "" else supplied;
        if (index == null and id.len == 0) return error.MissingToolId;
        if (!eq(try wire.str(item, "type") orelse "function", "function")) return error.InvalidToolType;
        const function = wire.field(item, "function") orelse return error.MissingFunction;
        if (function != .object) return error.InvalidFunction;
        const name = try wire.str(function, "name") orelse "";
        var existing = if (index) |i| b.find(i) else null;
        if (id.len != 0) {
            for (b.blocks.items, b.slots.items) |block, *slot| {
                if (block != .call or !eq(block.call.id, id)) continue;
                if (existing != null and existing != slot) return error.ConflictingToolId;
                if (index) |i| {
                    if (slot.key < limits.max.blocks and slot.key != i) return error.ConflictingToolId;
                    slot.key = i;
                }
                existing = slot;
                break;
            }
        }
        // Indexed calls, prose, and ID-only calls occupy disjoint key ranges.
        const slot = existing orelse if (id.len != 0)
            try b.tool(index orelse 2 * limits.max.blocks + b.blocks.items.len, id, name)
        else blk: {
            if (name.len == 0 or name.len > 1024) return error.InvalidToolCall;
            break :blk try b.add(index.?, .{ .call = .{ .id = "", .name = try b.arena.dupe(u8, name), .arguments = .{ .bytes = "{}" } } });
        };
        const call = &b.blocks.items[slot.index].call;
        if (id.len != 0 and call.id.len == 0) {
            if (id.len > 1024) return error.InvalidToolId;
            call.id = try b.arena.dupe(u8, id);
        } else if (id.len != 0 and !eq(call.id, id)) return error.ConflictingToolId;
        if (name.len != 0 and !eq(call.name, name)) return error.ConflictingToolName;
        const args = wire.field(function, "arguments") orelse return;
        switch (args) {
            .null => {},
            .string => try b.append(slot, .arguments, args.string),
            .object => try b.append(slot, .arguments, (span.function.arguments orelse return error.InvalidToolArguments).bytes),
            else => return error.InvalidToolArguments,
        }
    }
    fn usage(self: *Decoder, value: Value) !void {
        if (value != .object) return error.InvalidUsage;
        var u = self.message.usage orelse msg.Usage{};
        const input = try wire.number(value, "prompt_tokens");
        const output = try wire.number(value, "completion_tokens");
        self.prompt_known = self.prompt_known or input != null;
        self.output_known = self.output_known or output != null;
        const prompt = input orelse u.input +| u.cacheRead;
        self.cached_tokens = try wire.number(wire.field(value, "prompt_tokens_details") orelse .null, "cached_tokens") orelse
            try wire.number(wire.field(value, "prompt_token_details") orelse .null, "cached_tokens") orelse
            try wire.number(value, "num_cached_tokens") orelse self.cached_tokens;
        u.cacheRead = @min(prompt, self.cached_tokens);
        u.input = prompt - u.cacheRead;
        u.output = output orelse u.output;
        const total = try wire.number(value, "total_tokens") orelse 0;
        if (total > 0) {
            u.totalTokens = total;
            self.reported_total = true;
        } else if ((input != null or output != null) and (!self.reported_total or (self.prompt_known and self.output_known))) {
            u.totalTokens = try std.math.add(u64, prompt, u.output);
            self.reported_total = false;
        }
        u.contextIncomplete = if (!self.reported_total and !(self.prompt_known and self.output_known)) true else if (u.ambiguousTotal()) false else null;
        self.message.usage = u;
    }
    pub fn onFrame(self: *Decoder, event: Bytes, data: Bytes) !void {
        if (eq(event, "error")) return error.ProviderError;
        if (data.len == 0) return;
        if (self.done) return error.DataAfterDone;
        if (eq(data, "[DONE]")) {
            self.done = true;
            return error.TerminalReceived;
        }
        var pool = std.heap.ArenaAllocator.init(self.framer.allocator);
        defer pool.deinit();
        const scratch = pool.allocator();
        const packet = try wire.parse(scratch, data);
        if ((wire.field(packet, "error") orelse Value.null) != .null) return error.ProviderError;
        if (self.message.responseId == null) {
            const id = try wire.str(packet, "id") orelse "";
            if (id.len > 0) self.message.responseId = try self.builder.arena.dupe(u8, id);
        }
        if (wire.field(packet, "usage")) |u| if (u != .null) try self.usage(u);
        const choices = wire.field(packet, "choices") orelse return error.MissingChoices;
        if (choices != .array or choices.array.items.len > 1) return error.InvalidChoices;
        if (choices.array.items.len == 0) return;
        if (self.message.rawStopReason != null) return error.DataAfterFinish;
        const choice = choices.array.items[0];
        if (choice != .object or (try wire.number(choice, "index") orelse 0) != 0) return error.InvalidChoices;
        const delta = wire.field(choice, "delta") orelse Value.null;
        if (delta != .null and delta != .object) return error.InvalidDelta;
        if (wire.field(delta, "content")) |v| try self.content(v);
        if (wire.field(delta, "tool_calls")) |calls| if (calls != .null) {
            if (calls != .array) return error.InvalidToolCall;
            // Preserve object arguments verbatim rather than round-tripping numbers through f64.
            const spans = try std.json.parseFromSliceLeaky(PacketSpans, scratch, data, .{ .ignore_unknown_fields = true });
            const items = spans.choices[0].delta.tool_calls;
            if (items.len != calls.array.items.len) return error.InvalidToolCall;
            for (calls.array.items, items) |call, span| try self.tool(call, span);
        };
        if (try wire.str(choice, "finish_reason")) |reason| {
            self.message.rawStopReason = try self.builder.arena.dupe(u8, reason);
            self.message.stopReason = if (eq(reason, "stop")) .stop else if (eq(reason, "tool_calls")) .toolUse else if (eq(reason, "length") or eq(reason, "model_length")) .length else .@"error";
        }
    }
    pub fn finish(self: *Decoder) !msg.Message {
        if (self.sealed) return error.StreamClosed;
        self.sealed = true;
        if (!self.done) self.framer.end(self) catch |err| {
            if (err != error.TerminalReceived) return err;
        };
        var m = self.message;
        const reason = m.rawStopReason orelse return error.IncompleteStream;
        if (m.stopReason == .@"error") m.errorMessage = try self.builder.arena.print("Provider stopped with: {s}", .{reason});
        // Never publish a validated first call into a partial if a later call fails.
        var final = self.builder;
        final.blocks = try final.blocks.clone(final.arena);
        for (final.blocks.items, final.slots.items) |*block, slot| {
            if (block.* != .call or block.call.id.len != 0) continue;
            const id = try final.arena.print("rho{d:0>6}", .{slot.key});
            for (final.blocks.items) |other| if (other == .call and eq(other.call.id, id)) return error.DuplicateToolId;
            block.call.id = id;
        }
        try final.finish(m.stopReason.?, false);
        m.content = final.blocks.items;
        return m;
    }
};

fn callId(a: Allocator, source: Bytes) !Bytes {
    if (source.len == 9) {
        for (source) |ch| {
            if (!std.ascii.isAlphanumeric(ch)) break;
        } else return source;
    }
    if (source.len == 0) return error.InvalidToolId;
    const hash: u36 = @truncate(std.hash.Wyhash.hash(0, source));
    return a.print("{x:0>9}", .{hash});
}

fn assistant(a: Allocator, opts: Options, m: msg.Message, batch: *common.Batch) !?wire.Raw {
    if (m.stopReason == .@"error" or m.stopReason == .aborted) return null;
    const same = eq(m.api orelse "", api) and eq(m.model orelse "", opts.model) and eq(m.provider orelse "", opts.provider);
    var parts: common.Blocks = .empty;
    var calls: common.Blocks = .empty;
    for (m.content) |block| switch (block) {
        .text, .signed_text => {
            const text = block.visibleText().?;
            if (try common.nonblank(text)) try parts.append(a, try raw(a, .{ .type = "text", .text = text }));
        },
        .thinking => |thought| {
            if (!same or thought.redacted == true or !try common.nonblank(thought.thinking)) continue;
            try parts.append(a, try raw(a, .{ .type = "thinking", .thinking = .{.{ .type = "text", .text = thought.thinking }} }));
        },
        .call => |call| {
            if (m.stopReason == .length) {
                try batch.skip(a, call.id);
                continue;
            }
            if (m.stopReason != .toolUse or call.argumentsError != null) return error.InvalidToolCall;
            const id = try batch.addMapped(a, call, try callId(a, call.id));
            const args = try common.object(a, call.arguments);
            try calls.append(a, try raw(a, .{ .id = id, .type = "function", .function = .{ .name = call.name, .arguments = args.bytes } }));
        },
        .image => return error.InvalidAssistantBlock,
    };
    if (parts.items.len == 0 and calls.items.len == 0) return null;
    return try raw(a, .{
        .role = "assistant",
        .content = if (parts.items.len == 0) null else @as(?[]const wire.Raw, parts.items),
        .tool_calls = if (calls.items.len == 0) null else @as(?[]const wire.Raw, calls.items),
    });
}

pub fn request(a: Allocator, opts: Options, history: []const msg.Entry) !Bytes {
    var tools: common.Blocks = .empty;
    for ((try msg.replay(a, history)).items) |decl| {
        var strict = false;
        for (opts.strict) |rule| {
            if (!eq(rule.name, decl.name)) continue;
            if (!opts.supports_strict and rule.policy == .require) return error.StrictUnavailable;
            strict = opts.supports_strict;
        }
        try tools.append(a, try raw(a, .{ .type = "function", .function = .{
            .name = decl.name,
            .description = decl.description,
            .parameters = try common.object(a, decl.parameters),
            .strict = strict,
        } }));
    }
    var messages: common.Blocks = .empty;
    var system: std.ArrayList(u8) = .empty;
    var batch: common.Batch = .{};
    var budget: usize = limits.max.record - limits.max.frame;
    for (history) |entry| {
        if (entry.hidden or entry.detached_result) continue;
        const m = entry.message;
        if (m.role == .system) {
            for (m.content) |block| {
                const text = block.visibleText() orelse return error.InvalidSystemBlock;
                if (text.len == 0) continue;
                if (system.items.len != 0) try limits.append(a, &system, "\n\n", limits.max.record);
                try limits.append(a, &system, text, limits.max.record);
            }
            continue;
        }
        if (m.role != .toolResult) try batch.boundary();
        if (m.role == .assistant) {
            if (try assistant(a, opts, m, &batch)) |frame| try messages.append(a, frame);
            continue;
        }
        const call = if (m.role == .toolResult) try batch.answer(m) orelse continue else null;
        var parts: common.Blocks = .empty;
        if (m.summary) |s| try parts.append(a, try raw(a, .{ .type = "text", .text = s }));
        if (m.isError == true) try parts.append(a, try raw(a, .{ .type = "text", .text = "[tool error] " }));
        for (try common.projected(a, opts, m, &budget)) |part| switch (part) {
            .text => |s| if (s.len != 0) try parts.append(a, try raw(a, .{ .type = "text", .text = s })),
            .image => |img| try parts.append(a, try raw(a, .{ .type = "image_url", .image_url = try a.print("data:{s};base64,{s}", .{ img.mimeType, img.data }) })),
            else => return error.InvalidUserBlock,
        };
        if (parts.items.len == 0) try parts.append(a, try raw(a, .{ .type = "text", .text = "<empty>" }));
        try messages.append(a, if (call) |c|
            try raw(a, .{ .role = "tool", .tool_call_id = c.id, .name = c.name, .content = parts.items })
        else
            try raw(a, .{ .role = "user", .content = parts.items }));
    }
    try batch.boundary();
    if (system.items.len != 0) try messages.insert(a, 0, try raw(a, .{ .role = "system", .content = system.items }));
    return (try raw(a, .{
        .model = opts.model,
        .stream = true,
        .messages = messages.items,
        .tools = if (tools.items.len == 0) null else @as(?[]const wire.Raw, tools.items),
    })).bytes;
}

pub const Wait = @import("codex.zig").Wait;
pub const Reader = struct {
    ctx: *anyopaque,
    next: *const fn (*anyopaque, *const Cancel) anyerror!?Bytes,
    close: *const fn (*anyopaque) void,
};
pub const Transport = struct {
    ctx: *anyopaque,
    /// Return only after successful headers. Honor Wait while opening, not while reading.
    open: *const fn (*anyopaque, Bytes, Wait) anyerror!Reader,
};

pub fn run(a: Allocator, opts: Options, history: []const msg.Entry, transport: Transport) !msg.Message {
    try opts.cancel.check();
    var pool = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    defer pool.deinit();
    const body = try request(pool.allocator(), opts, history);
    const wait = Wait{ .cancel = opts.cancel, .clock = opts.clock, .deadline = opts.clock.now() +| opts.header_ms };
    try wait.check();
    const reader = transport.open(transport.ctx, body, wait) catch |err| {
        try wait.check();
        return err;
    };
    defer reader.close(reader.ctx);
    try wait.check();
    var decoder = Decoder.init(a, std.heap.c_allocator, opts);
    defer decoder.deinit();
    while (!decoder.done) {
        try opts.cancel.check();
        const chunk = try reader.next(reader.ctx, opts.cancel) orelse break;
        try opts.cancel.check();
        try decoder.feed(chunk);
    }
    try opts.cancel.check();
    return decoder.finish();
}
