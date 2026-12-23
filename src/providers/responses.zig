//! OpenAI Responses event and replay boundaries. Pi ai/src/api/openai-responses-shared.ts (MIT, Earendil Inc.).
const std = @import("std");
const msg = @import("../protocol/message.zig");
const wire = @import("../protocol/wire.zig");
const limits = @import("../limits.zig");
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
const Value = std.json.Value;
pub const routes = @import("responses_request.zig");

fn eq(x: Bytes, y: Bytes) bool {
    return std.mem.eql(u8, x, y);
}
fn required(v: Value, key: Bytes) !Bytes {
    return try wire.str(v, key) orelse error.InvalidResponseEvent;
}
fn identifier(v: Value, key: Bytes) !Bytes {
    const id = try required(v, key);
    if (id.len == 0 or id.len > 1024 or std.mem.findScalar(u8, id, '|') != null) return error.InvalidResponseId;
    return id;
}
pub const Grammar = struct { name: Bytes, property: Bytes };
pub const Options = struct {
    model: Bytes,
    provider: Bytes = "openai",
    api: Bytes = "openai-responses",
    grammar: []const Grammar = &.{},
    codex: bool = false,
    route_key: ?Bytes = null,
};
const Kind = enum { message, reasoning, function_call, custom_tool_call };
const Slot = struct {
    index: ?u64,
    id: Bytes,
    kind: Kind,
    name: Bytes = "",
    call_id: Bytes = "",
    data: std.ArrayList(u8) = .empty,
    signature: ?Bytes = null,
    input_seen: bool = false,
    input_done: bool = false,
    done: bool = false,
    truncated: bool = false,

    fn tool(self: *const Slot) bool {
        return self.kind == .function_call or self.kind == .custom_tool_call;
    }
    fn inputKey(self: *const Slot) Bytes {
        return if (self.kind == .function_call) "arguments" else "input";
    }
    fn verify(self: *const Slot, item: Value) !void {
        if (!eq(try required(item, "type"), @tagName(self.kind)) or !eq(try required(item, "id"), self.id)) return error.OutputIdentityMismatch;
        if (self.tool() and (!eq(try required(item, "call_id"), self.call_id) or !eq(try required(item, "name"), self.name))) return error.OutputIdentityMismatch;
    }
};

/// One response per arena. Only finish() exposes a dispatchable message.
pub const Decoder = struct {
    arena: Allocator,
    options: Options,
    slots: std.ArrayList(Slot) = .empty,
    response_id: ?Bytes = null,
    end_turn: ?bool = null,
    terminal: ?msg.Message = null,
    failed: bool = false,
    bytes: usize = 0,
    events: usize = 0,

    pub fn feed(self: *Decoder, raw: Bytes) !bool {
        if (self.failed or self.terminal != null) return error.ResponseClosed;
        errdefer self.failed = true;
        try limits.check(self.bytes, raw.len, limits.max.record);
        try limits.check(self.events, 1, limits.max.tokens);
        self.bytes += raw.len;
        self.events += 1;
        var scratch = std.heap.ArenaAllocator.init(std.heap.c_allocator);
        defer scratch.deinit();
        const event = try wire.parse(scratch.allocator(), raw);
        const tag = try required(event, "type");
        const response = wire.field(event, "response") orelse Value.null;
        if (eq(tag, "response.created") or eq(tag, "response.completed") or eq(tag, "response.incomplete") or
            eq(tag, "response.failed") or (self.options.codex and eq(tag, "response.done")))
        {
            if (response != .object) return error.InvalidResponseEvent;
            if (try wire.str(response, "id")) |id| {
                if (self.response_id) |old| {
                    if (!eq(id, old)) return error.OutputIdentityMismatch;
                } else self.response_id = try self.arena.dupe(u8, id);
            }
            if (eq(tag, "response.created")) return false;
            const status = try wire.str(response, "status") orelse if (eq(tag, "response.failed")) "failed" else return error.InvalidResponseStatus;
            if (!eq(tag, "response.done") and !eq(tag["response.".len..], status)) return error.InvalidResponseStatus;
            try self.finalize(status, response);
            return true;
        }
        if (eq(tag, "error")) {
            try self.finalize("failed", event);
            return true;
        }
        if (eq(tag, "response.output_item.added") or eq(tag, "response.output_item.done")) {
            try self.itemEvent(event, eq(tag, "response.output_item.done"));
            return false;
        }
        const kind: Kind = if (eq(tag, "response.output_text.delta") or eq(tag, "response.refusal.delta"))
            .message
        else if (eq(tag, "response.reasoning_text.delta") or eq(tag, "response.reasoning_summary_text.delta"))
            .reasoning
        else if (eq(tag, "response.function_call_arguments.delta") or eq(tag, "response.function_call_arguments.done"))
            .function_call
        else if (eq(tag, "response.custom_tool_call_input.delta") or eq(tag, "response.custom_tool_call_input.done"))
            .custom_tool_call
        else
            return false;
        const index = try wire.number(event, "output_index");
        const item_id = try wire.str(event, "item_id");
        const slot = (if (index != null) self.active(index) else try self.unindexed(kind, item_id)) orelse return error.MissingOutputItem;
        if (kind != slot.kind or slot.input_done) return error.OutputIdentityMismatch;
        if (item_id) |id| if (!eq(slot.id, id)) return error.OutputIdentityMismatch;
        const done = std.mem.endsWith(u8, tag, ".done");
        if (done) {
            slot.data.clearRetainingCapacity();
            slot.input_done = true;
        }
        try limits.append(self.arena, &slot.data, try required(event, if (done) slot.inputKey() else "delta"), limits.max.frame);
        slot.input_seen = true;
        return false;
    }

    fn unindexed(self: *Decoder, kind: Kind, id: ?Bytes) !?*Slot {
        if (kind == .function_call or kind == .custom_tool_call) return error.MissingToolOutputIndex;
        var found: ?*Slot = null;
        for (self.slots.items) |*slot| {
            if (slot.done or slot.kind != kind) continue;
            if (id) |wanted| if (!eq(wanted, slot.id)) continue;
            if (found != null) return error.AmbiguousOutputItem;
            found = slot;
        }
        return found;
    }
    fn active(self: *Decoder, index: ?u64) ?*Slot {
        for (self.slots.items) |*slot| if (!slot.done and slot.index == index) return slot;
        return null;
    }
    fn newSlot(self: *Decoder, index: ?u64, kind: Kind, item: Value) !*Slot {
        const id = try identifier(item, "id");
        var slot: Slot = .{ .index = index, .kind = kind, .id = try self.arena.dupe(u8, id) };
        if (slot.tool()) {
            if (index == null) return error.MissingToolOutputIndex;
            slot.call_id = try self.arena.dupe(u8, try identifier(item, "call_id"));
            slot.name = try self.arena.dupe(u8, try identifier(item, "name"));
        }
        for (self.slots.items) |prior| {
            if ((index != null and prior.index == index) or eq(prior.id, id)) return error.DuplicateOutputItem;
            if (slot.tool() and eq(slot.call_id, prior.call_id)) return error.DuplicateToolId;
        }
        try limits.check(self.slots.items.len, 1, limits.max.blocks);
        try self.slots.append(self.arena, slot);
        return &self.slots.items[self.slots.items.len - 1];
    }
    fn itemEvent(self: *Decoder, event: Value, done: bool) !void {
        const item = wire.field(event, "item") orelse return error.InvalidResponseEvent;
        const kind = std.meta.stringToEnum(Kind, try required(item, "type")) orelse return;
        const index = try wire.number(event, "output_index");
        const current = if (done and index == null) try self.unindexed(kind, try identifier(item, "id")) else self.active(index);
        const slot = if (current) |existing| blk: {
            if (!done) return error.DuplicateOutputItem;
            try existing.verify(item);
            break :blk existing;
        } else try self.newSlot(index, kind, item);
        if (slot.tool()) {
            if (done) if (try wire.str(item, "status")) |status| {
                if (eq(status, "incomplete")) slot.truncated = true else if (!eq(status, "completed")) return error.UnfinishedToolCall;
            };
            if (wire.field(item, slot.inputKey()) != null) {
                const input = try required(item, slot.inputKey());
                slot.data.clearRetainingCapacity();
                try limits.append(self.arena, &slot.data, input, limits.max.frame);
                slot.input_seen = done or input.len != 0;
            }
        } else if (done) {
            if (kind == .reasoning) slot.signature = try wire.encode(self.arena, item);
            const parts = wire.field(item, if (kind == .reasoning) "summary" else "content") orelse Value.null;
            if (parts == .array and parts.array.items.len > 0) {
                slot.data.clearRetainingCapacity();
                for (parts.array.items) |part| {
                    const text = try wire.str(part, "text") orelse try wire.str(part, "refusal") orelse continue;
                    if (kind == .reasoning and slot.data.items.len != 0) try limits.append(self.arena, &slot.data, "\n\n", limits.max.frame);
                    try limits.append(self.arena, &slot.data, text, limits.max.frame);
                }
            }
        }
        slot.done = done;
    }
    fn toolCall(self: *Decoder, slot: Slot) !msg.Call {
        if (!slot.done or slot.truncated or !slot.input_seen) return error.UnfinishedToolCall;
        const a = self.arena;
        const input = slot.data.items;
        var property: ?Bytes = null;
        const args = if (slot.kind == .function_call) blk: {
            var scratch = std.heap.ArenaAllocator.init(std.heap.c_allocator);
            defer scratch.deinit();
            if (try wire.parse(scratch.allocator(), input) != .object) return error.InvalidToolArguments;
            break :blk input;
        } else blk: {
            const key = for (self.options.grammar) |mapping| {
                if (eq(mapping.name, slot.name)) break mapping.property;
            } else "input";
            property = try a.dupe(u8, key);
            var object: Value = .{ .object = .empty };
            try object.object.put(a, key, .{ .string = input });
            break :blk try wire.encode(a, object);
        };
        try limits.check(0, args.len, limits.max.frame);
        return .{ .id = try a.print("{s}|{s}", .{ slot.call_id, slot.id }), .name = slot.name, .arguments = .{ .bytes = args }, .customInputProperty = property };
    }
    fn finalize(self: *Decoder, status: Bytes, response: Value) !void {
        const a = self.arena;
        var out = msg.Message{
            .role = .assistant,
            .api = self.options.api,
            .reasoningPrefix = self.options.route_key,
            .provider = self.options.provider,
            .model = self.options.model,
            .responseId = self.response_id,
            .stopReason = .stop,
            .rawStopReason = try a.dupe(u8, status),
        };
        if (wire.field(response, "end_turn")) |end| if (end == .bool) {
            self.end_turn = end.bool;
        };
        const detail = wire.field(response, "incomplete_details") orelse Value.null;
        const reason = try wire.str(detail, "reason");
        if (eq(status, "failed") or eq(status, "cancelled")) {
            out.stopReason = .@"error";
            const err = wire.field(response, "error") orelse response;
            const code = try wire.str(err, "code") orelse "unknown";
            const message = try wire.str(err, "message") orelse reason orelse "no message";
            out.errorMessage = try a.print("{s}: {s}", .{ code, message });
        } else if (eq(status, "incomplete")) {
            if (reason) |r| out.rawStopReason = try a.print("incomplete.{s}", .{r});
            if (eq(reason orelse "", "max_output_tokens")) {
                out.stopReason = .length;
            } else {
                out.stopReason = .@"error";
                out.errorMessage = try a.print("Response incomplete: {s}", .{reason orelse "unknown"});
            }
        } else if (!eq(status, "completed")) return error.InvalidResponseStatus;
        if (wire.field(response, "usage")) |usage| if (usage == .object) {
            const details = wire.field(usage, "input_tokens_details") orelse Value.null;
            const cached = try wire.number(details, "cached_tokens") orelse 0;
            const written = try wire.number(details, "cache_write_tokens") orelse 0;
            out.usage = .{
                .input = (try wire.number(usage, "input_tokens") orelse 0) -| cached -| written,
                .cacheRead = cached,
                .cacheWrite = written,
                .output = try wire.number(usage, "output_tokens") orelse 0,
                .reasoning = try wire.number(wire.field(usage, "output_tokens_details") orelse Value.null, "reasoning_tokens"),
                .totalTokens = try wire.number(usage, "total_tokens") orelse 0,
            };
        };
        if (out.stopReason == .stop or out.stopReason == .length) if (wire.field(response, "output")) |items| {
            if (items != .array) return error.InvalidResponseEvent;
            var matched: [limits.max.blocks]bool = @splat(false);
            for (items.array.items) |item| {
                const kind = try required(item, "type");
                if (eq(kind, "reasoning")) {
                    const encrypted = try wire.str(item, "encrypted_content") orelse continue;
                    if (encrypted.len == 0) continue;
                    const id = try identifier(item, "id");
                    for (self.slots.items, 0..) |*slot, i| {
                        if (slot.kind != .reasoning or !slot.done or !eq(slot.id, id)) continue;
                        if (matched[i]) return error.DuplicateOutputItem;
                        matched[i] = true;
                        var stored = try wire.parse(a, slot.signature orelse break);
                        const previous: Bytes = try wire.str(stored, "encrypted_content") orelse "";
                        if (previous.len == 0) {
                            try stored.object.put(a, "encrypted_content", .{ .string = encrypted });
                            const updated = try wire.encode(a, stored);
                            try limits.check(0, updated.len, limits.max.frame);
                            slot.signature = updated;
                        }
                        break;
                    }
                    continue;
                }
                if (out.stopReason != .stop or (!eq(kind, "function_call") and !eq(kind, "custom_tool_call"))) continue;
                const id = try identifier(item, "id");
                for (self.slots.items, 0..) |*slot, i| {
                    if (!slot.done or !eq(id, slot.id)) continue;
                    if (matched[i]) return error.DuplicateOutputItem;
                    matched[i] = true;
                    try slot.verify(item);
                    if (try wire.str(item, "status")) |state| if (!eq(state, "completed")) return error.UnfinishedToolCall;
                    if (wire.field(item, slot.inputKey()) != null) {
                        const input = try required(item, slot.inputKey());
                        if (slot.input_seen) {
                            if (!eq(input, slot.data.items)) return error.OutputIdentityMismatch;
                        } else {
                            try limits.append(a, &slot.data, input, limits.max.frame);
                            slot.input_seen = true;
                        }
                    }
                    break;
                } else return error.UnfinishedToolCall;
            }
            for (self.slots.items, 0..) |slot, i| if (out.stopReason == .stop and slot.tool() and !matched[i]) return error.UnfinishedToolCall;
        };
        std.mem.sort(Slot, self.slots.items, {}, struct {
            fn less(_: void, l: Slot, r: Slot) bool {
                return (l.index orelse std.math.maxInt(u64)) < (r.index orelse std.math.maxInt(u64));
            }
        }.less);
        var blocks: std.ArrayList(msg.Block) = .empty;
        for (self.slots.items) |slot| switch (slot.kind) {
            .message => try blocks.append(a, .{ .text = slot.data.items }),
            .reasoning => try blocks.append(a, .{ .thinking = .{ .thinking = slot.data.items, .thinkingSignature = slot.signature } }),
            .function_call, .custom_tool_call => if (out.stopReason == .stop or out.stopReason == .toolUse) {
                try blocks.append(a, .{ .call = try self.toolCall(slot) });
                out.stopReason = .toolUse;
            },
        };
        out.content = blocks.items;
        self.terminal = out;
    }

    pub fn finish(self: *Decoder) !msg.Message {
        if (self.failed) return error.ResponseClosed;
        if (self.terminal) |result| return result;
        self.failed = true;
        return error.MissingTerminalResponse;
    }
};

/// Only use calls from a successful toolUse turn. Foreign item IDs are not portable.
pub fn replayCall(a: Allocator, call: msg.Call, same_model: bool, custom_property: ?Bytes) !Bytes {
    if (call.argumentsError != null) return error.UnfinishedToolCall;
    const split = std.mem.cutScalar(u8, call.id, '|');
    const id = if (split) |pair| pair[0] else call.id;
    if (id.len == 0) return error.InvalidResponseId;
    const prefix: Bytes = if (custom_property == null) "fc_" else "ctc_";
    const item = if (split) |pair| pair[1] else "";
    const preserve = same_model and std.mem.startsWith(u8, item, prefix) and std.mem.findScalar(u8, item, '|') == null;
    const args = try wire.parse(a, call.arguments.bytes);
    if (args != .object) return error.InvalidToolArguments;
    return wire.encode(a, .{
        .type = if (custom_property == null) @as(Bytes, "function_call") else "custom_tool_call",
        .id = if (preserve) item else null,
        .call_id = id,
        .name = call.name,
        .status = "completed",
        .arguments = if (custom_property == null) call.arguments.bytes else null,
        .input = if (custom_property) |key| try required(args, key) else null,
    });
}

pub fn replayResult(a: Allocator, call_id: Bytes, custom: bool, text: Bytes) !Bytes {
    const id = std.mem.sliceTo(call_id, '|');
    if (id.len == 0) return error.InvalidResponseId;
    return wire.encode(a, .{ .type = if (custom) @as(Bytes, "custom_tool_call_output") else "function_call_output", .call_id = id, .output = text });
}
