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

const context = @import("chat_context.zig");
const openrouter = @import("openrouter.zig");
pub const Model = context.Model;
pub const request = context.request;

const Part = struct {
    slot: ?usize = null,
    bytes: std.ArrayList(u8) = .empty,
};

/// Lives for one request. Only finish() can expose executable calls.
pub const Decoder = struct {
    arena: Allocator,
    scratch: Allocator,
    sink: events.Sink,
    trace: @import("../telemetry.zig").Span = .{},
    model: Model,
    framer: wire.Framer,
    blocks: std.ArrayList(msg.Block) = .empty,
    parts: std.ArrayList(Part) = .empty,
    started: bool = false,
    closed: bool = false,
    clean_eof: bool = false,
    accepted_done: bool = false,
    usage: msg.Usage = .{},
    estimate: ?msg.Cost = null,
    has_usage: bool = false,
    input_known: bool = false,
    output_known: bool = false,
    reported_total: bool = false,
    check_overflow: bool = false,
    raw: ?Bytes = null,
    native: ?Bytes = null,
    is_openrouter: bool,
    response_id: ?Bytes = null,
    response_model: ?Bytes = null,
    request_sent: bool = false,
    // Set by the transport, never by assistant prose or server error text.
    retry_after_ms: ?u32 = null,
    timestamp: i64,
    bytes: usize = 0,
    tool_count: usize = 0,
    last_thought: ?usize = null,
    detail_block: ?usize = null,
    reasoning_opaque: ?Bytes = null,
    reasoning_details: @import("reasoning.zig").Stream = .{},

    pub fn init(arena: Allocator, scratch: Allocator, sink: events.Sink, model: Model) Decoder {
        return .{ .arena = arena, .scratch = scratch, .sink = sink, .model = model, .is_openrouter = openrouter.matches(model.provider, model.base_url), .framer = .{ .allocator = scratch, .kind = .sse }, .timestamp = os.nowMs(.REALTIME) };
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
        self.trace.first();
        var m = self.snapshot(.pending);
        m.thinkingLevel = null;
        try self.sink.emit(.{ .type = .message_start, .message = m });
    }
    pub fn snapshot(self: *Decoder, reason: msg.Stop) msg.Message {
        return .{ .role = .assistant, .content = self.blocks.items, .api = context.api, .provider = self.model.provider, .model = self.model.id, .timestamp = self.timestamp, .stopReason = reason, .rawStopReason = self.raw, .usage = self.usage, .responseId = self.response_id, .responseModel = self.response_model, .thinkingLevel = self.model.thinking };
    }
    fn update(self: *Decoder, d: events.Delta) !void {
        // Before sorting by provider slot, each part already holds exactly its streamed deltas.
        if (self.trace.active()) switch (d.type) {
            .text_end => self.trace.block(d.contentIndex, .text, d.content.?),
            .thinking_end => self.trace.block(d.contentIndex, .thinking, d.content.?),
            .toolcall_end => self.trace.block(d.contentIndex, .tool_call, self.parts.items[d.contentIndex].bytes.items),
            else => {},
        };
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
            .image, .signed_text => unreachable,
        }, .contentIndex = i });
        return i;
    }
    fn prose(self: *Decoder, field: ?Bytes, value: ?Bytes) !void {
        const s = value orelse return;
        if (s.len == 0) return;
        const thinking = field != null;
        const tag: std.meta.Tag(msg.Block) = if (thinking) .thinking else .text;
        var n = self.blocks.items.len;
        // Wire-only metadata is not a visible paragraph boundary. Reuse the published index.
        if (!thinking) while (n > 0 and self.blocks.items[n - 1] == .thinking and self.blocks.items[n - 1].thinking.thinking.len == 0) {
            n -= 1;
        };
        const reuse = n != 0 and self.detail_block != n - 1 and self.blocks.items[n - 1] == tag and (!thinking or std.mem.eql(u8, self.blocks.items[n - 1].thinking.thinkingSignature orelse field.?, field.?));
        const i = if (reuse) n - 1 else try self.add(if (thinking) .{ .thinking = .{ .thinking = "" } } else .{ .text = "" }, null);
        const buf = &self.parts.items[i].bytes;
        try limits.append(self.arena, buf, s, limits.max.frame);
        if (thinking) {
            self.last_thought = i;
            self.blocks.items[i].thinking.thinking = buf.items;
            if (self.blocks.items[i].thinking.thinkingSignature == null) self.blocks.items[i].thinking.thinkingSignature = field;
        } else self.blocks.items[i].text = buf.items;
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

    fn providerError(self: *Decoder, packet: Value) !void {
        if (self.is_openrouter) {
            const choices = wire.field(packet, "choices") orelse Value.null;
            const choice = if (choices == .array and choices.array.items.len == 1) choices.array.items[0] else Value.null;
            const normalized = (wire.str(choice, "finish_reason") catch null) orelse self.raw orelse "error";
            const supplied = (wire.str(choice, "native_finish_reason") catch null) orelse "";
            const native = if (supplied.len != 0) supplied else self.native orelse "";
            self.raw = if (native.len > 0 and !std.mem.eql(u8, normalized, native))
                try self.arena.print("{s}.{s}", .{ normalized, native })
            else
                try self.arena.dupe(u8, normalized);
        }
        return error.ProviderError;
    }

    pub fn onFrame(self: *Decoder, event: Bytes, data: Bytes) !void {
        if (self.closed) return error.DataAfterDone;
        const failed = std.mem.eql(u8, event, "error");
        if (failed and (!self.is_openrouter or data.len == 0)) return self.providerError(.null);
        if (data.len == 0) return;
        if (!failed and std.mem.eql(u8, data, "[DONE]")) {
            self.closed = true;
            return;
        }
        var pool = std.heap.ArenaAllocator.init(self.scratch);
        defer pool.deinit();
        const packet = wire.parse(pool.allocator(), data) catch |err| return if (failed) self.providerError(.null) else err;
        if (failed or (wire.field(packet, "error") orelse Value.null) != .null) return self.providerError(packet);
        try self.start();
        if (self.response_id == null) if (try wire.str(packet, "id")) |v| {
            self.response_id = try self.arena.dupe(u8, v);
        };
        if (self.response_model == null) if (try wire.str(packet, "model")) |id| {
            if (id.len > 0 and !std.mem.eql(u8, id, self.model.id)) self.response_model = try self.arena.dupe(u8, id);
        };
        if (wire.field(packet, "usage")) |u| if (u != .null) {
            if (u != .object) return error.InvalidUsage;
            const input = try wire.number(u, "prompt_tokens");
            const output = try wire.number(u, "completion_tokens");
            const total = try wire.number(u, "total_tokens");
            const details = wire.field(u, "prompt_tokens_details") orelse Value.null;
            const reads = (try wire.number(details, "cached_tokens")) orelse (try wire.number(u, "prompt_cache_hit_tokens")) orelse (try wire.number(u, "cached_tokens"));
            const writes = (try wire.number(details, "cache_write_tokens")) orelse (try wire.number(u, "cache_write_tokens"));
            const completion = wire.field(u, "completion_tokens_details") orelse Value.null;
            const reasoning = (try wire.number(completion, "reasoning_tokens")) orelse (try wire.number(u, "reasoning_tokens"));
            const image = try wire.number(completion, "image_tokens");
            const previous = self.usage;
            if (input != null or output != null or total != null or reads != null or writes != null or reasoning != null or image != null) {
                // Supplemental fields are cumulative, not a second charge. A reasoning-only
                // frame supplies no new total and must not erase one already reported.
                const prompt = input orelse self.usage.input +| self.usage.cacheRead +| self.usage.cacheWrite;
                self.usage.cacheRead = reads orelse self.usage.cacheRead;
                self.usage.cacheWrite = writes orelse self.usage.cacheWrite;
                self.input_known = (self.input_known or input != null) and prompt >= self.usage.cacheRead +| self.usage.cacheWrite;
                self.output_known = self.output_known or output != null;
                self.usage.input = prompt -| self.usage.cacheRead -| self.usage.cacheWrite;
                self.usage.output = output orelse self.usage.output;
                if (total) |reported| {
                    self.usage.totalTokens = reported;
                    self.reported_total = reported != 0;
                } else if (self.input_known and self.output_known and (input != null or output != null)) {
                    self.usage.totalTokens = prompt +| self.usage.output;
                    self.reported_total = false;
                }
                self.usage.contextIncomplete = if (!self.reported_total and !(self.input_known and self.output_known)) true else if (self.usage.ambiguousTotal()) false else null;
                self.usage.reasoning = reasoning orelse self.usage.reasoning orelse 0;
                self.usage.imageOutput = image orelse self.usage.imageOutput;
                self.has_usage = true;
            }
            // A local relay may speak OpenRouter accounting. A new cumulative meter
            // without a matching charge cannot reuse the previous partial bill.
            if (self.is_openrouter or std.mem.eql(u8, self.model.provider, "local")) {
                const accounting = wire.field(u, "cost") != null or wire.field(u, "is_byok") != null or wire.field(u, "cost_details") != null;
                const changed = self.usage.totalTokens != previous.totalTokens or self.usage.output != previous.output or self.usage.input != previous.input or self.usage.cacheRead != previous.cacheRead or self.usage.cacheWrite != previous.cacheWrite;
                if (previous.cost == null or previous.cost.?.totalFromProvider != true) self.estimate = previous.cost;
                if (accounting or changed) self.usage.cost = self.estimate;
                if (accounting) {
                    openrouter.applyBill(&self.usage, u);
                    if (self.usage.cost != null) self.has_usage = true;
                }
            }
        };
        const choices = wire.field(packet, "choices") orelse return error.MissingChoices;
        if (choices != .array or choices.array.items.len > 1) return error.InvalidChoices;
        if (choices.array.items.len == 0) return;
        if (self.raw != null) return error.DataAfterFinish;
        const choice = choices.array.items[0];
        if (((try wire.number(choice, "index")) orelse 0) != 0) return error.InvalidChoices;
        if (wire.field(choice, "delta")) |d| {
            if (d != .object) return error.InvalidDelta;
            for ([_]Bytes{ "reasoning_content", "reasoning", "reasoning_text" }) |field| {
                const text = try wire.str(d, field) orelse continue;
                if (text.len == 0) continue;
                try self.prose(field, text);
                break;
            }
            if (try wire.str(d, "reasoning_opaque")) |hidden| if (hidden.len != 0) {
                if (self.last_thought == null) self.last_thought = try self.add(.{ .thinking = .{ .thinking = "" } }, null);
                self.reasoning_opaque = try self.arena.dupe(u8, hidden);
            };
            if (wire.field(d, "reasoning_details")) |details| if (details == .array) {
                for (details.array.items) |delta| try self.reasoning_details.add(self.arena, pool.allocator(), delta);
                if (self.reasoning_details.items.items.len > 0 and self.detail_block == null) self.detail_block = try self.add(.{ .thinking = .{ .thinking = "" } }, null);
            };
            try self.prose(null, try wire.str(d, "content"));
            if (wire.field(d, "tool_calls")) |calls| if (calls != .null) {
                if (calls != .array) return error.InvalidTool;
                for (calls.array.items) |c| try self.tool(c);
            };
        }
        if (self.is_openrouter) {
            if (wire.str(choice, "native_finish_reason") catch null) |native| {
                if (native.len > 0) self.native = try self.arena.dupe(u8, native);
            }
        }
        if (try wire.str(choice, "finish_reason")) |reason| self.raw = try self.arena.dupe(u8, reason);
    }

    /// A complete provider termination is independent of accepting its content.
    pub fn terminated(self: *const Decoder) bool {
        // [DONE] can precede an HTTP short body or a failed sink. Only a clean
        // transport return and complete decoder flush can establish the outcome.
        if (!self.clean_eof) return false;
        const reason = self.raw orelse return self.accepted_done;
        return std.meta.stringToEnum(enum { stop, length, tool_calls, function_call, content_filter }, reason) != null;
    }
    pub fn finish(self: *Decoder) !msg.Message {
        try self.framer.end(self);
        self.clean_eof = true;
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
        else if (self.is_openrouter and (std.mem.eql(u8, reason, "error") or std.mem.eql(u8, reason, "content_filter"))) {
            try self.endBlocks(false);
            var failed = self.snapshot(.@"error");
            failed.errorMessage = try self.arena.print("OpenRouter finish_reason: {s}", .{reason});
            if (self.native) |native| try openrouter.finish(self.arena, &failed, reason, native);
            return failed;
        } else return error.InvalidFinishReason;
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
        if (self.detail_block) |index| self.blocks.items[index].thinking.thinkingSignature = try self.reasoning_details.signature(self.arena);
        if (self.reasoning_opaque) |hidden| {
            const thought = &self.blocks.items[self.last_thought.?].thinking;
            const signature = try wire.encode(self.arena, .{ .field = thought.thinkingSignature, .reasoning_opaque = hidden });
            try limits.check(0, signature.len, limits.max.frame);
            thought.thinkingSignature = signature;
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
        // Compatibility [DONE] without finish_reason only counts after successful validation.
        self.accepted_done = self.raw == null;
        var message = self.snapshot(stop);
        if (self.native) |native| try openrouter.finish(self.arena, &message, reason, native);
        return message;
    }

    fn endBlocks(self: *Decoder, include_calls: bool) !void {
        for (self.blocks.items, 0..) |b, i| switch (b) {
            .text => |s| try self.update(.{ .type = .text_end, .contentIndex = i, .content = s }),
            .thinking => |s| try self.update(.{ .type = .thinking_end, .contentIndex = i, .content = s.thinking }),
            .call => |c| if (include_calls) try self.update(.{ .type = .toolcall_end, .contentIndex = i, .toolCall = c }),
            .image, .signed_text => unreachable,
        };
    }
};
