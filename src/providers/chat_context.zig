//! Chat Completions request-only projection. No entry, journal or executable tool is modified.
// Pi ai/src/api/{transform-messages,openai-completions,openai-completions-reasoning}.ts
// and ai/src/utils/hash.ts. Copyright (c) 2026 Earendil Inc. (MIT).
const std = @import("std");
const msg = @import("../protocol/message.zig");
const wire = @import("../protocol/wire.zig");
const limits = @import("../limits.zig");
const signatures = @import("reasoning.zig");
const Allocator = std.mem.Allocator;
const Bytes = []const u8;

pub const api = "openai-completions";
// Pi coding-agent/core/messages.ts (MIT, Earendil Inc.). Stored summaries are user data.
pub fn summaryFrame(role: msg.Role) struct { prefix: Bytes, suffix: Bytes } {
    return switch (role) {
        .compactionSummary => .{ .prefix = "The conversation history before this point was compacted into the following summary:\n\n<summary>\n", .suffix = "\n</summary>" },
        .branchSummary => .{ .prefix = "The following is a summary of a branch that this conversation came back from:\n\n<summary>\n", .suffix = "</summary>" },
        else => unreachable,
    };
}
pub const Model = struct {
    id: Bytes,
    provider: Bytes = "local",
    base_url: ?Bytes = null,
    thinking: Bytes = "off",
    require_finish: bool = true,
    virtual: bool = false,
    output_limit: ?u32 = null,
    images: msg.ImageProjection = .enabled,
    auto_resize: bool = true,
    image_limits: msg.ImageLimits = .{},

    pub fn same(self: Model, m: msg.Message) bool {
        return eq(api, m.api orelse "") and eq(self.id, m.model orelse "") and eq(self.provider, m.provider orelse "");
    }
};
fn eq(x: Bytes, y: Bytes) bool {
    return std.mem.eql(u8, x, y);
}

const RequestCall = struct { id: Bytes, type: enum { function } = .function, function: struct { name: Bytes, arguments: Bytes } };
const Input = struct { type: enum { text, image_url }, text: ?Bytes = null, image_url: ?struct { url: Bytes } = null };
const RequestMessage = struct {
    role: enum { system, user, assistant, tool },
    content: wire.Raw,
    tool_call_id: ?Bytes = null,
    tool_calls: ?[]const RequestCall = null,
    reasoning_content: ?Bytes = null,
    reasoning: ?Bytes = null,
    reasoning_text: ?Bytes = null,
    reasoning_opaque: ?Bytes = null,
    reasoning_details: ?wire.Raw = null,
};
const RequestTool = struct { type: enum { function } = .function, function: msg.Declaration };

// Pi's shortHash uses JavaScript charCodeAt (UTF-16 code units) and wrapping u32 math.
fn normalize(a: Allocator, id: Bytes, openai: bool) !Bytes {
    const sep = std.mem.findScalar(u8, id, '|') orelse {
        if (!openai or id.len <= 40) return id;
        var end: usize = 40;
        while (end > 0 and id[end] & 0xc0 == 0x80) end -= 1;
        return id[0..end];
    };
    var short: [40]u8 = undefined;
    var len: usize = 0;
    var prefix: usize = 0;
    var h1: u32 = 0xdeadbeef;
    var h2: u32 = 0x41c6ce57;
    var it = (try std.unicode.Utf8View.init(id)).iterator();
    while (it.i < id.len) {
        const pos = it.i;
        const cp = it.nextCodepoint().?;
        var units: [2]u16 = undefined;
        const n: usize = if (cp <= 0xffff) blk: {
            units[0] = @intCast(cp);
            break :blk 1;
        } else blk: {
            units[0] = @intCast(0xd800 + ((cp - 0x10000) >> 10));
            units[1] = @intCast(0xdc00 + (cp & 0x3ff));
            break :blk 2;
        };
        if (pos == sep) prefix = len;
        for (units[0..n]) |unit| {
            h1 = (h1 ^ unit) *% 2654435761;
            h2 = (h2 ^ unit) *% 1597334677;
            if (pos == sep and sep + 1 == id.len) continue;
            const byte: u8 = @truncate(unit);
            if (len < short.len) short[len] = if (unit < 128 and (std.ascii.isAlphanumeric(byte) or byte == '-' or byte == '_')) byte else '_';
            len += 1;
        }
    }
    if (len == 0) return error.InvalidToolId;
    if (len <= short.len) return a.dupe(u8, short[0..len]);
    h1 = ((h1 ^ (h1 >> 16)) *% 2246822507) ^ ((h2 ^ (h2 >> 13)) *% 3266489909);
    h2 = ((h2 ^ (h2 >> 16)) *% 2246822507) ^ ((h1 ^ (h1 >> 13)) *% 3266489909);
    var hash: [16]u8 = undefined;
    const n = std.fmt.printInt(&hash, h2, 36, .lower, .{});
    const count: usize = @min(8, n + std.fmt.printInt(hash[n..], h1, 36, .lower, .{}));
    return std.mem.concat(a, u8, &.{ short[0..@min(prefix, 39 - count)], "_", hash[0..count] });
}

const Reasoning = struct {
    const Field = enum { reasoning_content, reasoning, reasoning_text };
    fields: [3]std.ArrayList(u8) = @splat(.empty),
    hidden: ?Bytes = null,
    details: std.ArrayList(u8) = .empty,
    encrypted: std.StringHashMapUnmanaged(void) = .empty,
    has_legacy: bool = false,

    fn addDetails(self: *Reasoning, a: Allocator, body: Bytes) !void {
        if (body.len + 2 > limits.max.frame - self.details.items.len) return error.ReasoningSignatureTooLarge;
        try self.details.append(a, if (self.details.items.len == 0) '[' else ',');
        try self.details.appendSlice(a, body);
    }

    fn add(self: *Reasoning, a: Allocator, part: msg.Thought) !void {
        const signature = std.mem.trim(u8, part.thinkingSignature orelse return, " \t\r\n");
        var field: Bytes = signature;
        if (signature.len > 0 and (signature[0] == '[' or signature[0] == '{')) {
            const value = try signatures.parsed(a, signature) orelse return;
            if (signatures.valid(value)) {
                try self.addDetails(a, signature[1 .. signature.len - 1]);
                if (self.has_legacy) for (value.array.items) |item| {
                    if (try signatures.encryptedKey(a, item)) |key| try self.encrypted.put(a, key, {});
                };
                return;
            }
            const opaque_value = (wire.str(value, "reasoning_opaque") catch return) orelse return;
            if (opaque_value.len == 0) return;
            const name = wire.str(value, "field") catch return;
            if (name != null and std.meta.stringToEnum(Field, name.?) == null) return;
            self.hidden = opaque_value;
            field = name orelse return;
        }
        if (part.redacted orelse false) return;
        const key = std.meta.stringToEnum(Field, field) orelse return;
        const text = &self.fields[@backingInt(key)];
        try limits.append(a, text, part.thinking, limits.max.record);
    }
    fn apply(self: *Reasoning, a: Allocator, out: *RequestMessage, legacy: []const signatures.Legacy) !void {
        for (legacy) |item| {
            if ((try self.encrypted.getOrPut(a, item.key)).found_existing) continue;
            try self.addDetails(a, item.raw);
        }
        if (self.details.items.len > 0) {
            try limits.append(a, &self.details, "]", limits.max.frame);
            out.reasoning_details = .{ .bytes = self.details.items };
        }
        out.reasoning_opaque = self.hidden;
        inline for (std.enums.values(Field)) |key| {
            const text = self.fields[@backingInt(key)].items;
            if (text.len != 0) @field(out, @tagName(key)) = text;
        }
    }
};

fn image(a: Allocator, item: msg.Image) !Input {
    return .{ .type = .image_url, .image_url = .{ .url = try a.print("data:{s};base64,{s}", .{ item.mimeType, item.data }) } };
}

pub fn blocks(a: Allocator, model: Model, m: msg.Message) ![]const msg.Block {
    if (model.images == .enabled) return m.content;
    const note: Bytes = if (model.images == .blocked) "Image reading is disabled." else if (m.role == .toolResult) "(tool image omitted: model does not support images)" else "(image omitted: model does not support images)";
    if (!m.hasImages()) return m.content;
    var out: std.ArrayList(msg.Block) = .empty;
    var previous = false;
    for (m.content) |part| {
        const placeholder = part == .image;
        if (!placeholder or !previous) try out.append(a, if (placeholder) .{ .text = note } else part);
        previous = placeholder;
    }
    return out.items;
}

fn projectReasoning(a: Allocator, m: msg.Message, out: *RequestMessage) !void {
    var legacy: std.ArrayList(signatures.Legacy) = .empty;
    if (m.stopReason == .toolUse) for (m.content) |part| {
        if (part != .call) continue;
        if (part.call.thoughtSignature) |signature| {
            if (try signatures.legacy(a, signature)) |detail| try legacy.append(a, detail);
        }
    };
    var reasoning: Reasoning = .{ .has_legacy = legacy.items.len != 0 };
    for (m.content) |part| if (part == .thinking) {
        try reasoning.add(a, part.thinking);
    };
    try reasoning.apply(a, out, legacy.items);
}

/// Count the outgoing fields, not discarded signatures, foreign thinking or truncated calls.
pub fn assistantChars(a: Allocator, model: Model, m: msg.Message) !u64 {
    const chars = std.unicode.calcUtf16LeLen;
    var units: u64 = 0;
    var metadata = false;
    for (m.content) |part| switch (part) {
        .text => |text| units += try chars(text),
        .signed_text => |signed| units += try chars(signed.text),
        .thinking => metadata = true,
        .call => |call| if (m.stopReason == .toolUse) {
            units += try chars(call.name) + try chars(call.arguments.bytes);
            metadata = metadata or call.thoughtSignature != null;
        },
        .image => return error.InvalidAssistantBlock,
    };
    if (units == 0 or !metadata or !model.same(m)) return units;
    var out = RequestMessage{ .role = .assistant, .content = .{ .bytes = "null" } };
    try projectReasoning(a, m, &out);
    inline for (.{ "reasoning_content", "reasoning", "reasoning_text", "reasoning_opaque" }) |field| {
        if (@field(out, field)) |text| units += try chars(text);
    }
    if (out.reasoning_details) |details| units += try chars(details.bytes);
    return units;
}

const Projection = struct {
    image_budget: usize,
    a: Allocator,
    model: Model,
    messages: std.ArrayList(RequestMessage) = .empty,
    pending: std.ArrayList(struct { source: Bytes, mapped: Bytes, answered: bool = false }) = .empty,
    images: std.ArrayList(Input) = .empty,
    image_number: usize = 0,

    fn projected(self: *Projection, m: msg.Message) ![]const msg.Block {
        if (self.model.images != .enabled) return blocks(self.a, self.model, m);
        return @import("../attachments.zig").project(self.a, m.content, if (self.model.auto_resize) self.model.image_limits else null, &self.image_budget);
    }

    fn addCall(self: *Projection, c: msg.Call, same: bool) !RequestCall {
        try limits.check(self.pending.items.len, 1, limits.max.blocks);
        const id = if (same) c.id else try normalize(self.a, c.id, eq(self.model.provider, "openai"));
        for (self.pending.items) |p| if (eq(id, p.mapped)) return error.ToolIdCollision;
        try self.pending.append(self.a, .{ .source = c.id, .mapped = id });
        return .{ .id = id, .function = .{ .name = c.name, .arguments = c.arguments.bytes } };
    }
    fn assistant(self: *Projection, m: msg.Message) !void {
        if (m.stopReason == .@"error" or m.stopReason == .aborted) return;
        const same = self.model.same(m);
        var text: std.ArrayList(u8) = .empty;
        var calls: std.ArrayList(RequestCall) = .empty;
        for (m.content) |part| switch (part) {
            .text => |t| try text.appendSlice(self.a, t),
            .signed_text => |part_text| try text.appendSlice(self.a, part_text.text),
            .thinking => {},
            .call => |c| if (m.stopReason == .toolUse) {
                try calls.append(self.a, try self.addCall(c, same));
            },
            .image => return error.InvalidAssistantBlock,
        };
        // Chat Completions requires assistant content or calls, even with reasoning metadata.
        if (text.items.len == 0 and calls.items.len == 0) return;
        var out: RequestMessage = .{ .role = .assistant, .content = .{ .bytes = if (text.items.len == 0) "null" else try wire.encode(self.a, text.items) }, .tool_calls = if (calls.items.len != 0) calls.items else null };
        if (same) try projectReasoning(self.a, m, &out);
        try self.messages.append(self.a, out);
    }
    fn user(self: *Projection, m: msg.Message) !void {
        var parts: std.ArrayList(Input) = .empty;
        for (try self.projected(m)) |part| switch (part) {
            .text => |t| try parts.append(self.a, .{ .type = .text, .text = t }),
            .image => |img| try parts.append(self.a, try image(self.a, img)),
            else => return error.InvalidUserBlock,
        };
        try self.messages.append(self.a, .{ .role = .user, .content = .{ .bytes = try wire.encode(self.a, parts.items) } });
    }
    fn result(self: *Projection, m: msg.Message) !void {
        // Results from a filtered or length-truncated call have no model-side partner.
        const id = for (self.pending.items) |*p| {
            if (!eq(p.source, m.toolCallId orelse return)) continue;
            if (p.answered) return error.DuplicateToolResult;
            p.answered = true;
            break p.mapped;
        } else return;
        var text: std.ArrayList(u8) = .empty;
        const before = self.image_number;
        for (try self.projected(m)) |part| switch (part) {
            .text => |t| {
                if (text.items.len != 0) try text.append(self.a, '\n');
                try text.appendSlice(self.a, t);
            },
            .image => |img| {
                if (self.images.items.len == 0) try self.images.append(self.a, .{ .type = .text, .text = "Attached image(s) from tool result:" });
                if (self.image_number == before) try self.images.append(self.a, .{ .type = .text, .text = try self.a.print("Tool call {s}:", .{try wire.encode(self.a, id)}) });
                self.image_number += 1;
                const label = try self.a.print("[Image {d}]", .{self.image_number});
                if (text.items.len != 0) try text.append(self.a, '\n');
                try text.appendSlice(self.a, label);
                try self.images.append(self.a, .{ .type = .text, .text = label });
                try self.images.append(self.a, try image(self.a, img));
            },
            else => return error.InvalidToolResult,
        };
        try self.messages.append(self.a, .{ .role = .tool, .tool_call_id = id, .content = .{ .bytes = try wire.encode(self.a, text.items) } });
    }
    fn finish(self: *Projection) !void {
        for (self.pending.items) |call| if (!call.answered) {
            try self.messages.append(self.a, .{ .role = .tool, .tool_call_id = call.mapped, .content = .{ .bytes = "\"No result provided\"" } });
        };
        self.pending.clearRetainingCapacity();
        if (self.images.items.len != 0) {
            try self.messages.append(self.a, .{ .role = .user, .content = .{ .bytes = try wire.encode(self.a, self.images.items) } });
            self.images.clearRetainingCapacity();
            self.image_number = 0;
        }
    }
};

/// Cache identity for token accounting, not authentication.
pub fn contextKey(system: Bytes, tools: []const msg.Declaration) u64 {
    const hash = std.hash.Wyhash.hash;
    var key = hash(0, system);
    for (tools) |tool| {
        key = hash(hash(hash(key, tool.name), tool.description), tool.parameters.bytes);
    }
    return key & std.math.maxInt(u53); // Exact even in a JavaScript JSON reader.
}

pub fn request(arena: Allocator, model: Model, history: []const msg.Entry) !Bytes {
    return project(arena, model, history, null);
}
pub fn project(arena: Allocator, model: Model, history: []const msg.Entry, usage: ?*msg.Usage) !Bytes {
    return projectWithBudget(arena, model, history, usage, limits.max.record - limits.max.frame);
}
fn projectWithBudget(arena: Allocator, model: Model, history: []const msg.Entry, usage: ?*msg.Usage, budget: usize) anyerror!Bytes {
    if (model.virtual) return error.UnroutedVirtualModel;
    const active = try msg.replay(arena, history);
    const tools = try arena.alloc(RequestTool, active.items.len);
    for (tools, active.items) |*t, d| t.* = .{ .function = d };
    var projection: Projection = .{ .a = arena, .model = model, .image_budget = budget };
    var system: std.ArrayList(u8) = .empty;
    for (history) |entry| {
        const m = entry.message;
        if (usage) |u| if (u.imageProjection == null and m.hasImages()) {
            u.imageProjection = model.images;
        };
        if (m.role != .system and m.role != .toolResult) try projection.finish();
        switch (m.role) {
            .system => for (m.content) |b| {
                if (b != .text or b.text.len == 0) continue;
                if (system.items.len != 0) try system.appendSlice(arena, "\n\n");
                try system.appendSlice(arena, b.text);
            },
            .user, .custom => try projection.user(m),
            .compactionSummary, .branchSummary => {
                const frame = summaryFrame(m.role);
                const body = try std.mem.concat(arena, u8, &.{ frame.prefix, m.summary orelse return error.InvalidSummary, frame.suffix });
                try projection.user(try msg.Message.text(arena, .user, body));
            },
            .assistant => try projection.assistant(m),
            .toolResult => if (!entry.detached_result) try projection.result(m),
        }
    }
    try projection.finish();
    if (system.items.len != 0) try projection.messages.insert(arena, 0, .{ .role = .system, .content = .{ .bytes = try wire.encode(arena, system.items) } });
    if (usage) |u| u.contextKey = contextKey(system.items, active.items);
    const local = eq(model.provider, "local");
    const encoded = try wire.encode(arena, .{
        .model = model.id,
        .messages = projection.messages.items,
        .stream = true,
        .stream_options = .{ .include_usage = true },
        .max_tokens = if (local) model.output_limit else null,
        .max_completion_tokens = if (local) null else model.output_limit,
        .reasoning_effort = if (eq(model.thinking, "off")) null else @as(?Bytes, model.thinking),
        .tools = if (tools.len == 0) null else @as(?[]const RequestTool, tools),
    });
    if (encoded.len > limits.max.record and projection.image_budget < budget) return projectWithBudget(arena, model, history, usage, 0);
    try limits.check(0, encoded.len, limits.max.record);
    return encoded;
}
