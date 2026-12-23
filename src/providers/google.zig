//! Gemini / Vertex content projection and per-part stream state.
//! Pi ai/src/api/google-shared.ts (MIT, Earendil Inc.).
const std = @import("std");
const msg = @import("../protocol/message.zig");
const limits = @import("../limits.zig");
const wire = @import("../protocol/wire.zig");
const common = @import("replay_common.zig");
const raw = common.raw;
const eq = common.eq;
const Bytes = []const u8;
const Allocator = std.mem.Allocator;
const Blocks = common.Blocks;
pub const native = @import("google_native.zig");
pub const Level = enum { off, minimal, low, medium, high, xhigh };

pub const Options = struct {
    model: Bytes,
    provider: Bytes = "google",
    vertex: bool = false,
    images: msg.ImageProjection = .enabled,
    resize: ?msg.ImageLimits = .{},
    thinking: ?Level = null,
    max_tokens: ?u32 = null,

    pub fn api(self: Options) Bytes {
        return if (self.vertex or eq(self.provider, "google-vertex")) "google-vertex" else "google-generative-ai";
    }
};

fn thinkingConfig(a: Allocator, opts: Options, level: Level) !wire.Raw {
    if (level == .off) return raw(a, .{ .thinkingBudget = 0 });
    const id = try std.ascii.allocLowerString(a, opts.model);
    const generation = major(id) orelse 0;
    if (generation >= 4 or (generation == 3 and (std.mem.find(u8, id, "-flash") != null or std.mem.find(u8, id, "-pro") != null)) or
        eq(id, "gemini-flash-latest") or eq(id, "gemini-flash-lite-latest") or std.mem.find(u8, id, "gemma-4") != null or std.mem.find(u8, id, "gemma4") != null)
        return raw(a, .{ .includeThoughts = true, .thinkingLevel = try std.ascii.allocUpperString(a, @tagName(level)) });
    const pro = std.mem.find(u8, id, "2.5-pro") != null;
    const flash = std.mem.find(u8, id, "2.5-flash") != null;
    const budget: i32 = if (!pro and !flash) -1 else switch (level) {
        .minimal => if (std.mem.find(u8, id, "2.5-flash-lite") != null) 512 else 128,
        .low => 2048,
        .medium => 8192,
        .high, .xhigh => if (pro) 32768 else 24576,
        .off => unreachable,
    };
    return raw(a, .{ .includeThoughts = true, .thinkingBudget = budget });
}

pub fn major(model: Bytes) ?u32 {
    for (model, 0..) |_, index| {
        var tail = model[index..];
        if (!std.ascii.startsWithIgnoreCase(tail, "gemini-")) continue;
        tail = tail[7..];
        if (std.ascii.startsWithIgnoreCase(tail, "live-")) tail = tail[5..];
        var digits: usize = 0;
        while (digits < tail.len and std.ascii.isDigit(tail[digits])) digits += 1;
        if (digits != 0) return std.fmt.parseInt(u32, tail[0..digits], 10) catch null;
    }
    return null;
}

pub fn signature(same: bool, value: ?Bytes) ?Bytes {
    if (!same) return null;
    const s = value orelse return null;
    if (s.len == 0 or s.len % 4 != 0) return null;
    const body = std.mem.trimEnd(u8, s, "=");
    if (s.len - body.len > 2) return null;
    for (body) |b| if (!std.ascii.isAlphanumeric(b) and std.mem.findScalar(u8, "+/_-", b) == null) return null;
    return s;
}

/// One accumulator per provider part. A signature is metadata, never a role change.
pub const Part = struct {
    data: std.ArrayList(u8) = .empty,
    thought: ?bool = null,
    retained: std.ArrayList(u8) = .empty,

    pub fn append(self: *Part, a: Allocator, delta: Bytes, thought: ?bool, incoming: ?Bytes) !void {
        if (thought) |flag| {
            if (self.thought != null and self.thought != flag) return error.PartKindChanged;
            self.thought = flag;
        } else if (delta.len != 0 and self.thought == null) self.thought = false;
        try limits.append(a, &self.data, delta, limits.max.frame);
        if (incoming) |s| if (s.len != 0) {
            self.retained.clearRetainingCapacity();
            try limits.append(a, &self.retained, s, limits.max.frame);
        };
    }
    pub fn block(self: Part) msg.Block {
        const s = self.retained.items;
        if (self.thought == true) return .{ .thinking = .{ .thinking = self.data.items, .thinkingSignature = if (s.len != 0) s else null } };
        if (s.len != 0) return .{ .signed_text = .{ .text = self.data.items, .textSignature = s } };
        return .{ .text = self.data.items };
    }
};

const Content = struct { role: enum { user, model }, parts: []const wire.Raw };
const Projection = struct {
    a: Allocator,
    opts: Options,
    nested: bool,
    ids: bool,
    budget: usize = limits.max.record - limits.max.frame,
    contents: std.ArrayList(Content) = .empty,
    results: Blocks = .empty,
    deferred_images: std.ArrayList(Content) = .empty,
    ordered: []msg.Message = &.{},
    incompatible_turn: bool = false,
    batch: common.Batch = .{},

    fn flush(self: *Projection) !void {
        if (self.results.items.len == 0) return;
        try self.contents.append(self.a, .{ .role = .user, .parts = self.results.items });
        self.results = .empty;
        try self.contents.appendSlice(self.a, self.deferred_images.items);
        self.deferred_images.clearRetainingCapacity();
    }
    fn result(self: *Projection, m: msg.Message) !void {
        const call = try self.batch.answer(m) orelse return;
        // Gemini 2 pairs same-name calls positionally: order the results before
        // projecting any images, even if the host recorded completions out of order.
        if (self.ordered.len == 0) self.ordered = try self.a.alloc(msg.Message, self.batch.calls.items.len);
        self.ordered[call.position] = m;
        if (self.batch.remaining != 0) return;
        for (self.batch.calls.items, self.ordered) |original, answer| try self.writeResult(original, answer);
        self.ordered = &.{};
    }
    fn writeResult(self: *Projection, call: common.Batch.Call, m: msg.Message) !void {
        const a = self.a;
        var images: Blocks = .empty;
        var lines: std.ArrayList(Bytes) = .empty;
        for (try common.projected(a, self.opts, m, &self.budget)) |b| switch (b) {
            .text => |s| try lines.append(a, s),
            .image => |item| try images.append(a, try raw(a, .{ .inlineData = item })),
            else => return error.InvalidToolResult,
        };
        const joined = try std.mem.join(a, "\n", lines.items);
        const value: Bytes = if (try common.nonblank(joined)) joined else if (images.items.len != 0) "(see attached image)" else "";
        const response = if (m.isError == true) try raw(a, .{ .@"error" = value }) else try raw(a, .{ .output = value });
        try self.results.append(a, try raw(a, .{ .functionResponse = .{
            .name = call.name,
            .response = response,
            .id = if (self.ids) call.id else null,
            .parts = if (self.nested and images.items.len != 0) images.items else null,
        } }));
        if (!self.nested and images.items.len != 0) {
            try images.insert(a, 0, try raw(a, .{ .text = "Tool result image:" }));
            const turn = Content{ .role = .user, .parts = images.items };
            if (self.opts.vertex or eq(self.opts.provider, "google-vertex")) {
                try self.deferred_images.append(a, turn);
            } else {
                try self.flush();
                try self.contents.append(a, turn);
            }
        }
    }
    fn assistant(self: *Projection, m: msg.Message) !void {
        if (m.stopReason == .aborted or m.stopReason == .@"error") return;
        const same = eq(m.model orelse "", self.opts.model) and eq(m.provider orelse "", self.opts.provider) and
            eq(m.api orelse self.opts.api(), self.opts.api()) and m.responseModel == null;
        var parts: Blocks = .empty;
        const a = self.a;
        for (m.content) |b| switch (b) {
            .text, .signed_text, .thinking => {
                if (b == .thinking and b.thinking.redacted == true) continue;
                const sig = signature(same, switch (b) {
                    .thinking => b.thinking.thinkingSignature,
                    .signed_text => b.signed_text.textSignature,
                    else => null,
                });
                const text = b.visibleText() orelse b.thinking.thinking;
                if (sig == null and !try common.nonblank(text)) continue;
                try parts.append(a, try raw(a, .{ .text = text, .thought = if (same and b == .thinking) @as(?bool, true) else null, .thoughtSignature = sig }));
            },
            .call => |c| {
                if (m.stopReason == .length) {
                    try self.batch.skip(a, c.id);
                    continue;
                }
                if (m.stopReason != .toolUse or c.argumentsError != null) return error.InvalidToolCall;
                if (self.batch.calls.items.len == 0 and (major(self.opts.model) orelse 0) >= 3 and
                    signature(same, c.thoughtSignature) == null)
                    self.incompatible_turn = true;
                const id = try self.batch.add(a, c);
                try parts.append(a, try raw(a, .{
                    .functionCall = .{ .name = c.name, .args = try common.object(a, c.arguments), .id = if (self.ids) id else null },
                    .thoughtSignature = signature(same, c.thoughtSignature),
                }));
            },
            .image => return error.InvalidAssistantBlock,
        };
        if (parts.items.len != 0) try self.contents.append(a, .{ .role = .model, .parts = parts.items });
    }
};

pub fn request(a: Allocator, opts: Options, history: []const msg.Entry) !Bytes {
    const generation = major(opts.model);
    var p = Projection{
        .a = a,
        .opts = opts,
        .nested = (generation orelse 3) >= 3,
        .ids = (generation orelse 0) >= 3 or std.mem.startsWith(u8, opts.model, "claude-") or std.mem.startsWith(u8, opts.model, "gpt-oss-"),
    };
    var system: Blocks = .empty;
    for (history) |entry| {
        if (entry.hidden or entry.detached_result) continue;
        const m = entry.message;
        if (m.role != .toolResult and m.role != .system) {
            try p.batch.boundary();
            try p.flush();
        }
        switch (m.role) {
            .system => for (m.content) |b| {
                const s = b.visibleText() orelse return error.InvalidSystemBlock;
                if (try common.nonblank(s)) try system.append(a, try raw(a, .{ .text = s }));
            },
            .assistant => try p.assistant(m),
            .toolResult => try p.result(m),
            .user, .custom, .branchSummary, .compactionSummary => {
                var parts: Blocks = .empty;
                if (m.summary) |summary| try parts.append(a, try raw(a, .{ .text = summary }));
                for (try common.projected(a, opts, m, &p.budget)) |b| switch (b) {
                    .text => |s| if (try common.nonblank(s)) try parts.append(a, try raw(a, .{ .text = s })),
                    .image => |item| try parts.append(a, try raw(a, .{ .inlineData = item })),
                    else => return error.InvalidUserBlock,
                };
                if (parts.items.len != 0) {
                    p.incompatible_turn = false;
                    try p.contents.append(a, .{ .role = .user, .parts = parts.items });
                }
            },
        }
    }
    try p.batch.boundary();
    if (p.incompatible_turn) return error.MissingThoughtSignature;
    try p.flush();
    var tools: Blocks = .empty;
    for ((try msg.replay(a, history)).items) |decl| {
        try tools.append(a, try raw(a, .{ .name = decl.name, .description = decl.description, .parametersJsonSchema = try common.object(a, decl.parameters) }));
    }
    const config = if (opts.thinking == null and opts.max_tokens == null) null else try raw(a, .{
        .thinkingConfig = if (opts.thinking) |level| try thinkingConfig(a, opts, level) else null,
        .maxOutputTokens = opts.max_tokens,
    });
    return (try raw(a, .{
        .contents = p.contents.items,
        .systemInstruction = if (system.items.len == 0) null else try raw(a, .{ .parts = system.items }),
        .generationConfig = config,
        .tools = if (tools.items.len == 0) null else try raw(a, .{.{ .functionDeclarations = tools.items }}),
    })).bytes;
}

test "thought is explicit and each part retains its last non-empty signature" {
    const t = std.testing;
    var pool = std.heap.ArenaAllocator.init(t.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var part: Part = .{};
    try part.append(a, "", null, "AQID");
    try part.append(a, "", null, "");
    try part.append(a, "", null, null);
    try t.expectEqualStrings("AQID", part.block().signed_text.textSignature);
    var thought: Part = .{};
    try thought.append(a, "one", true, "AQID");
    try thought.append(a, " two", null, "AB-_");
    try t.expectEqualStrings("AB-_", thought.block().thinking.thinkingSignature.?);
    var h: msg.History = .{};
    defer h.deinit(t.allocator);
    _ = try h.append(t.allocator, .{ .role = .assistant, .model = "gemini-3", .provider = "google", .content = &.{ part.block(), thought.block() } });
    const current = try request(a, .{ .model = "gemini-3" }, h.entries.items);
    try t.expectEqual(2, std.mem.count(u8, current, "thoughtSignature"));
    const other = try request(a, .{ .model = "gemini-4" }, h.entries.items);
    try t.expect(std.mem.find(u8, other, "thought") == null and std.mem.find(u8, other, "one two") != null);
}
