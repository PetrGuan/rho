//! Native message events. Pi ai/src/api/anthropic-messages.ts (MIT, Earendil Inc.).
const std = @import("std");
const msg = @import("../protocol/message.zig");
const wire = @import("../protocol/wire.zig");
const common = @import("replay_common.zig");
const Builder = @import("block_stream.zig").Builder;
const eq = common.eq;
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
const Value = std.json.Value;

fn required(value: Value, key: Bytes) !Bytes {
    return try wire.str(value, key) orelse error.InvalidMessageEvent;
}

pub const State = struct {
    pub const Options = @import("anthropic.zig").Options;
    opts: Options,
    b: Builder,
    m: msg.Message,
    stopped: bool = false,
    empty_input: [@import("../limits.zig").max.blocks]bool = @splat(false),

    pub fn init(a: Allocator, opts: Options) State {
        return .{ .opts = opts, .b = .{ .arena = a }, .m = .{
            .role = .assistant,
            .api = "anthropic-messages",
            .provider = opts.provider,
            .model = opts.model,
            .stopReason = .pending,
        } };
    }
    pub fn endMarker(_: *State) !void {
        return error.MissingMessageStop;
    }
    fn usage(self: *State, doc: Value) !void {
        const usage_value = wire.field(doc, "usage") orelse return;
        if (usage_value == .null) return;
        if (usage_value != .object) return error.InvalidUsage;
        var u = self.m.usage orelse msg.Usage{};
        u.input = try wire.number(usage_value, "input_tokens") orelse u.input;
        u.output = try wire.number(usage_value, "output_tokens") orelse u.output;
        u.cacheRead = try wire.number(usage_value, "cache_read_input_tokens") orelse u.cacheRead;
        u.cacheWrite = try wire.number(usage_value, "cache_creation_input_tokens") orelse u.cacheWrite;
        u.cacheWrite1h = try wire.number(wire.field(usage_value, "cache_creation") orelse .null, "ephemeral_1h_input_tokens") orelse u.cacheWrite1h;
        u.totalTokens = try std.math.add(u64, try std.math.add(u64, u.input, u.output), try std.math.add(u64, u.cacheRead, u.cacheWrite));
        if (eq(self.opts.provider, "openrouter")) @import("openrouter.zig").applyBill(&u, usage_value);
        self.m.usage = u;
    }
    fn start(self: *State, tmp: Allocator, data: Bytes, index: u64, value: Value) !void {
        const tag = try required(value, "type");
        const b = &self.b;
        if (eq(tag, "text")) {
            const slot = try b.add(index, .{ .text = "" });
            try b.append(slot, .text, try wire.str(value, "text") orelse "");
        } else if (eq(tag, "thinking")) {
            const slot = try b.add(index, .{ .thinking = .{ .thinking = "" } });
            try b.append(slot, .thinking, try wire.str(value, "thinking") orelse "");
            try b.append(slot, .signature, try wire.str(value, "signature") orelse "");
        } else if (eq(tag, "redacted_thinking")) {
            const signature = try required(value, "data");
            if (signature.len == 0) return error.InvalidMessageEvent;
            _ = try b.add(index, .{ .thinking = .{ .redacted = true, .thinking = "[Reasoning redacted]", .thinkingSignature = try b.arena.dupe(u8, signature) } });
        } else if (eq(tag, "tool_use")) {
            const name = try self.opts.toolName(try required(value, "name"), true);
            const slot = try b.tool(index, try required(value, "id"), name);
            if (wire.field(value, "input")) |input| {
                if (input != .object) return error.InvalidToolArguments;
                if (input.object.count() == 0) {
                    self.empty_input[slot.index] = true;
                } else {
                    const Frame = struct { content_block: struct { input: wire.Span } };
                    const frame = try std.json.parseFromSliceLeaky(Frame, tmp, data, .{ .ignore_unknown_fields = true });
                    try b.append(slot, .arguments, frame.content_block.input.bytes);
                }
            }
        } else return error.UnsupportedContentBlock;
    }
    pub fn event(self: *State, tmp: Allocator, name: Bytes, data: Bytes) !bool {
        const v = try wire.parse(tmp, data);
        const tag = try required(v, "type");
        if (name.len != 0 and !eq(name, tag)) return error.InvalidMessageEvent;
        if (eq(tag, "error")) return error.ProviderError;
        if (eq(tag, "ping")) return false;
        const a = self.b.arena;
        if (eq(tag, "message_start")) {
            try self.opts.validateNames();
            if (self.m.responseId != null) return error.DuplicateMessage;
            const start_message = wire.field(v, "message") orelse return error.InvalidMessageEvent;
            if (wire.field(start_message, "content")) |initial| {
                if (initial != .array or initial.array.items.len != 0) return error.UnsupportedContentBlock;
            }
            self.m.responseId = try a.dupe(u8, try required(start_message, "id"));
            if (try wire.str(start_message, "model")) |id| if (!eq(id, self.opts.model)) {
                self.m.responseModel = try a.dupe(u8, id);
            };
            try self.usage(start_message);
            return false;
        }
        if (self.m.responseId == null) return error.MissingMessageStart;
        if (eq(tag, "message_stop")) {
            if (self.m.stopReason == .pending) return error.MissingStopReason;
            self.stopped = true;
            return true;
        }
        if (eq(tag, "message_delta")) {
            try self.usage(v);
            const delta = wire.field(v, "delta") orelse return error.InvalidMessageEvent;
            const reason = try wire.str(delta, "stop_reason") orelse return false;
            if (self.m.rawStopReason != null) return error.DuplicateStopReason;
            self.m.rawStopReason = try a.dupe(u8, reason);
            self.m.stopReason = if (eq(reason, "end_turn") or eq(reason, "stop_sequence") or eq(reason, "pause_turn")) .stop else if (eq(reason, "tool_use")) .toolUse else if (eq(reason, "max_tokens")) .length else .@"error";
            if (self.m.stopReason == .@"error") {
                const details = wire.field(delta, "stop_details") orelse Value.null;
                self.m.errorMessage = if (try wire.str(details, "explanation")) |s| try a.dupe(u8, s) else try a.print("Provider stopped with: {s}", .{reason});
            }
            return false;
        }
        if (self.m.rawStopReason != null) return error.DataAfterFinish;
        const index = try wire.number(v, "index") orelse return error.InvalidMessageEvent;
        if (eq(tag, "content_block_start")) {
            try self.start(tmp, data, index, wire.field(v, "content_block") orelse return error.InvalidMessageEvent);
            return false;
        }
        const slot = self.b.find(index) orelse return error.MissingBlock;
        const block = self.b.blocks.items[slot.index];
        if (eq(tag, "content_block_stop")) {
            if (block == .call and slot.data.items.len == 0 and self.empty_input[slot.index]) try self.b.append(slot, .arguments, "{}");
            try self.b.close(slot);
            return false;
        }
        if (!eq(tag, "content_block_delta") or (block == .thinking and block.thinking.redacted == true)) return error.InvalidMessageEvent;
        const delta = wire.field(v, "delta") orelse return error.InvalidMessageEvent;
        const kind = try required(delta, "type");
        if (eq(kind, "text_delta")) try self.b.append(slot, .text, try required(delta, "text")) else if (eq(kind, "thinking_delta")) try self.b.append(slot, .thinking, try required(delta, "thinking")) else if (eq(kind, "signature_delta")) try self.b.append(slot, .signature, try required(delta, "signature")) else if (eq(kind, "input_json_delta")) try self.b.append(slot, .arguments, try required(delta, "partial_json")) else return error.UnsupportedContentDelta;
        return false;
    }
    pub fn finish(self: *State) !msg.Message {
        if (!self.stopped) return error.MissingMessageStop;
        for (self.b.slots.items) |slot| if (!slot.closed) return error.UnfinishedBlock;
        if (self.m.stopReason == .toolUse) for (self.b.blocks.items) |block| {
            if (block == .thinking and !try common.nonblank(block.thinking.thinkingSignature orelse "")) return error.MissingThinkingSignature;
        };
        try self.b.finish(self.m.stopReason.?, true);
        self.m.content = self.b.blocks.items;
        return self.m;
    }
};
