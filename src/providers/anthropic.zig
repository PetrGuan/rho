//! Anthropic Messages projection. Pi ai/src/api/{anthropic-messages,transform-messages,
//! strict-tool-limits}.ts (MIT, Earendil Inc.). No change to journal entries or tool permissions.
const std = @import("std");
const msg = @import("../protocol/message.zig");
const wire = @import("../protocol/wire.zig");
const limits = @import("../limits.zig");
const Cancel = @import("../platform.zig").Cancel;
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
const Raw = wire.Raw;
const Blocks = std.ArrayList(Raw);
const Frame = struct { role: enum { user, assistant, system }, content: []const Raw };
const common = @import("replay_common.zig");
pub const Strict = common.Strict;
pub const Decoder = @import("block_stream.zig").Stream(@import("anthropic_stream.zig").State);
pub const Alias = struct { local: Bytes, remote: Bytes };
pub const Options = struct {
    model: Bytes,
    provider: Bytes = "anthropic",
    max_tokens: u32 = 4096,
    mid_system: bool = false,
    inline_tools: bool = false,
    threads: bool = false,
    strict: []const Strict = &.{},
    aliases: []const Alias = &.{},
    cache: bool = false,
    images: msg.ImageProjection = .enabled,
    resize: ?msg.ImageLimits = .{},

    pub fn validateNames(self: Options) !void {
        try limits.check(0, self.aliases.len, limits.max.blocks);
        for (self.aliases, 0..) |alias, i| {
            if (alias.local.len == 0 or alias.remote.len == 0 or eq(alias.remote, placeholder)) return error.InvalidToolName;
            for (self.aliases[0..i]) |prior| {
                if (eq(prior.local, alias.local) or eq(prior.remote, alias.remote)) return error.AmbiguousToolName;
            }
        }
    }
    pub fn toolName(self: Options, name: Bytes, inbound: bool) !Bytes {
        var mapped: ?Bytes = null;
        for (self.aliases) |alias| {
            const from = if (inbound) alias.remote else alias.local;
            const to = if (inbound) alias.local else alias.remote;
            if (!eq(from, name)) continue;
            if (mapped != null or to.len == 0 or from.len == 0) return error.AmbiguousToolName;
            mapped = to;
        }
        if (mapped == null) for (self.aliases) |alias| {
            if (eq(if (inbound) alias.local else alias.remote, name)) return error.AmbiguousToolName;
        };
        return mapped orelse name;
    }
};
const placeholder = "__rho_deferred_placeholder__";
const image_note = "(image attached after the tool results)";
const Tool = struct {
    name: Bytes,
    description: Bytes,
    input_schema: Raw,
    strict: ?bool = null,
    defer_loading: ?bool = null,
};
const Payload = struct {
    model: Bytes,
    max_tokens: u32,
    stream: bool = true,
    system: ?[]const Raw = null,
    tools: ?[]const Tool = null,
    cache_control: ?struct { type: enum { ephemeral } = .ephemeral } = null,
    messages: []const Frame,
    thread: ?struct { type: enum { create, @"continue" }, previous_message_id: ?Bytes = null } = null,
};

const eq = common.eq;
const nonblank = common.nonblank;
const raw = common.raw;
const object = common.object;
const mapId = common.mapId;
fn text(a: Allocator, value: Bytes) !Raw {
    return raw(a, .{ .type = "text", .text = value });
}
fn image(a: Allocator, value: msg.Image) !Raw {
    return raw(a, .{ .type = "image", .source = .{ .type = "base64", .media_type = value.mimeType, .data = value.data } });
}

const Projection = struct {
    a: Allocator,
    opts: Options,
    downgrade: bool,
    preferred: bool = false,
    native: bool = false,
    checkpoint_count: ?usize = null,
    checkpoint_id: ?Bytes = null,
    truncated: std.ArrayList(Bytes) = .empty,
    messages: std.ArrayList(Frame) = .empty,
    system: Blocks = .empty,
    delayed: std.ArrayList(Frame) = .empty,
    pending: std.ArrayList(struct { original: Bytes, id: Bytes, name: Bytes, answered: bool = false }) = .empty,
    results: Blocks = .empty,
    attachments: Blocks = .empty,
    image_budget: usize = limits.max.record - limits.max.frame,

    fn definition(self: *Projection, decl: msg.Declaration) !Tool {
        if (eq(decl.name, placeholder)) return error.ReservedToolName;
        const name = try self.opts.toolName(decl.name, false);
        if (eq(name, placeholder) or !eq(try self.opts.toolName(name, true), decl.name)) return error.AmbiguousToolName;
        var tool = Tool{ .name = name, .description = decl.description, .input_schema = try object(self.a, decl.parameters) };
        for (self.opts.strict) |rule| {
            if (!eq(decl.name, rule.name)) continue;
            if (rule.policy == .require or !self.downgrade) tool.strict = true;
            if (rule.policy == .prefer and !self.downgrade) self.preferred = true;
            break;
        }
        return tool;
    }
    fn update(self: *Projection, m: msg.Message, initial: bool) !void {
        const a = self.a;
        var parts: Blocks = .empty;
        for (m.content) |block| {
            if (block != .text) return error.InvalidSystemBlock;
            if (try nonblank(block.text)) try parts.append(a, try text(a, block.text));
        }
        if (initial or !self.opts.mid_system) return self.system.appendSlice(a, parts.items);
        if (self.native) {
            const added = m.toolsAdded orelse &.{};
            removed: for (m.toolsRemoved orelse &.{}) |old| {
                for (added) |new| if (eq(old.name, new.name)) continue :removed;
                try parts.append(a, try raw(a, .{ .type = "tool_removal", .tool = .{ .type = "tool_reference", .name = try self.opts.toolName(old.name, false) } }));
            }
            for (added) |decl| try parts.append(a, try raw(a, .{ .type = "tool_addition", .tool = .{ .type = "tool_definition", .definition = try self.definition(decl) } }));
        }
        if (parts.items.len != 0) try self.delayed.append(a, .{ .role = .system, .content = parts.items });
    }
    fn flushSystem(self: *Projection) !void {
        try self.messages.appendSlice(self.a, self.delayed.items);
        self.delayed.clearRetainingCapacity();
    }
    fn assistant(self: *Projection, m: msg.Message) !void {
        const a = self.a;
        if (m.stopReason == .aborted or m.stopReason == .@"error") return;
        const same = eq(m.api orelse "", "anthropic-messages") and eq(m.provider orelse "", self.opts.provider) and eq(m.responseModel orelse m.model orelse "", self.opts.model);
        var parts: Blocks = .empty;
        for (m.content) |block| switch (block) {
            .text => |s| if (try nonblank(s)) try parts.append(a, try text(a, s)),
            .signed_text => |p| if (try nonblank(p.text)) try parts.append(a, try text(a, p.text)),
            .thinking => |thought| {
                const signature = thought.thinkingSignature orelse "";
                if (same and signature.len > 0) {
                    try parts.append(a, if (thought.redacted == true)
                        try raw(a, .{ .type = "redacted_thinking", .data = signature })
                    else
                        try raw(a, .{ .type = "thinking", .thinking = thought.thinking, .signature = signature }));
                } else if (thought.redacted != true and try nonblank(thought.thinking)) try parts.append(a, try text(a, thought.thinking));
            },
            .image => return error.InvalidAssistantBlock,
            .call => |call| {
                if (m.stopReason == .length) {
                    try limits.check(self.truncated.items.len, 1, limits.max.blocks);
                    try self.truncated.append(a, call.id);
                    continue;
                }
                if (m.stopReason != .toolUse or call.argumentsError != null) return error.InvalidToolCall;
                const id = try mapId(a, call.id);
                for (self.pending.items) |p| if (eq(p.id, id)) return error.ToolIdCollision;
                try limits.check(self.pending.items.len, 1, limits.max.blocks);
                try self.pending.append(a, .{ .original = call.id, .id = id, .name = call.name });
                try parts.append(a, try raw(a, .{ .type = "tool_use", .id = id, .name = try self.opts.toolName(call.name, false), .input = try object(a, call.arguments) }));
            },
        };
        if (parts.items.len == 0) return;
        try self.flushSystem();
        try self.messages.append(a, .{ .role = .assistant, .content = parts.items });
        if (same and m.responseModel == null and self.messages.items.len == self.checkpoint_count and
            (m.stopReason == .stop or m.stopReason == .toolUse)) self.checkpoint_id = m.responseId;
    }
    fn projected(self: *Projection, m: msg.Message) ![]const msg.Block {
        return common.projected(self.a, self.opts, m, &self.image_budget);
    }
    fn user(self: *Projection, m: msg.Message) !void {
        var parts: Blocks = .empty;
        for (try self.projected(m)) |block| switch (block) {
            .text => |s| if (try nonblank(s)) try parts.append(self.a, try text(self.a, s)),
            .image => |img| try parts.append(self.a, try image(self.a, img)),
            else => return error.InvalidUserBlock,
        };
        if (parts.items.len > 0) try self.messages.append(self.a, .{ .role = .user, .content = parts.items });
    }
    fn result(self: *Projection, m: msg.Message) !void {
        const a = self.a;
        for (self.truncated.items, 0..) |id, i| {
            if (!eq(m.toolCallId orelse "", id)) continue;
            _ = self.truncated.swapRemove(i);
            return;
        }
        const pending = for (self.pending.items) |*call| {
            if (eq(m.toolCallId orelse "", call.original)) break call;
        } else return error.OrphanToolResult;
        if (pending.answered) return error.DuplicateToolResult;
        pending.answered = true;
        const failed = m.isError orelse false;
        const blocks = try self.projected(m);
        var list: Blocks = .empty;
        var lines: std.ArrayList(Bytes) = .empty;
        var images = false;
        var has_text = false;
        var previous = false;
        for (blocks) |block| switch (block) {
            .text => |s| {
                try lines.append(a, s);
                if (try nonblank(s)) has_text = true;
                previous = eq(s, image_note);
            },
            .image => |img| {
                if (failed) {
                    if (!images) {
                        const caption = try a.print("Images from the error result of tool call {s} ({s}):", .{ pending.id, pending.name });
                        try self.attachments.append(a, try text(a, caption));
                    }
                    if (!previous) try lines.append(a, image_note);
                    previous = true;
                    try self.attachments.append(a, try image(a, img));
                }
                images = true;
            },
            else => return error.InvalidToolResult,
        };
        const content = if (!failed and images) blk: {
            if (!has_text) try list.append(a, try text(a, "(see attached image)"));
            for (blocks) |block| {
                if (block == .text and !try nonblank(block.text)) continue;
                try list.append(a, if (block == .image) try image(a, block.image) else try text(a, block.text));
            }
            break :blk try raw(a, list.items);
        } else try raw(a, try std.mem.join(a, "\n", lines.items));
        try self.results.append(a, try raw(a, .{ .type = "tool_result", .tool_use_id = pending.id, .content = content, .is_error = failed }));
        if (self.results.items.len != self.pending.items.len) return;
        try self.results.appendSlice(a, self.attachments.items);
        try self.messages.append(a, .{ .role = .user, .content = self.results.items });
        self.pending.clearRetainingCapacity();
        self.results = .empty;
        self.attachments.clearRetainingCapacity();
    }

    fn build(self: *Projection, history: []const msg.Entry) !Payload {
        try self.opts.validateNames();
        const a = self.a;
        var initial = true;
        var initial_tools: []const msg.Declaration = &.{};
        for (history) |entry| {
            if (entry.hidden or entry.detached_result) continue;
            const m = entry.message;
            if (m.role != .system and m.role != .toolResult) {
                if (self.pending.items.len != 0) return error.MissingToolResult;
                self.truncated.clearRetainingCapacity();
            }
            switch (m.role) {
                .system => {
                    if (initial) {
                        initial_tools = m.toolsAdded orelse &.{};
                        self.native = self.opts.mid_system and self.opts.inline_tools and initial_tools.len != 0;
                    }
                    try self.update(m, initial);
                },
                .assistant => try self.assistant(m),
                .user, .custom => try self.user(m),
                .toolResult => try self.result(m),
                .compactionSummary, .branchSummary => {
                    const frame = @import("chat_context.zig").summaryFrame(m.role);
                    const body = try std.mem.concat(a, u8, &.{ frame.prefix, m.summary orelse return error.InvalidSummary, frame.suffix });
                    try self.user(try msg.Message.text(a, .user, body));
                },
            }
            initial = false;
        }
        if (self.pending.items.len != 0) return error.MissingToolResult;
        try self.flushSystem();
        const declarations = if (self.native) initial_tools else (try msg.replay(a, history)).items;
        var tools: std.ArrayList(Tool) = .empty;
        for (declarations) |decl| try tools.append(a, try self.definition(decl));
        if (self.native) try tools.append(a, .{
            .name = placeholder,
            .description = "Reserved. Never call this tool.",
            .input_schema = .{ .bytes = "{\"type\":\"object\",\"properties\":{}}" },
            .defer_loading = true,
        });
        return .{
            .model = self.opts.model,
            .max_tokens = self.opts.max_tokens,
            .cache_control = if (self.opts.cache) .{} else null,
            .system = if (self.system.items.len != 0) self.system.items else null,
            .messages = self.messages.items,
            .tools = if (tools.items.len != 0) tools.items else null,
        };
    }
};

pub fn request(arena: Allocator, opts: Options, history: []const msg.Entry) !Bytes {
    var projection: Projection = .{ .a = arena, .opts = opts, .downgrade = false };
    return (try raw(arena, try projection.build(history))).bytes;
}

const Checkpoint = struct {
    count: usize,
    hash: [32]u8,
    reply: [256]u8 = @splat(0),
    len: usize,
};
const Lease = struct {
    serial: u64 = 0,
    previous: ?Checkpoint = null,
    no_threads: bool = false,
};

/// One instance per session, endpoint and authenticated account. Claiming a
/// prefix removes it before I/O, so two callers never continue the same reply.
pub const Session = struct {
    gate: @import("../runtime.zig").Gate = .{},
    state: Lease = .{},

    pub fn deinit(self: *Session) void {
        self.gate.deinit();
    }
    fn claim(self: *Session) !Lease {
        self.gate.lock();
        defer self.gate.unlock();
        self.state.serial = try std.math.add(u64, self.state.serial, 1);
        defer self.state.previous = null;
        return self.state;
    }
    fn commit(self: *Session, lease: Lease, checkpoint: ?Checkpoint) void {
        self.gate.lock();
        defer self.gate.unlock();
        if (self.state.serial != lease.serial) return;
        self.state.no_threads = lease.no_threads;
        self.state.previous = checkpoint;
    }
};

fn fingerprint(a: Allocator, opts: Options, payload: Payload, count: usize, reply: ?Frame) ![32]u8 {
    var hash = std.crypto.hash.sha2.Sha256.init(.{});
    hash.update((try raw(a, .{ .provider = opts.provider, .model = payload.model, .system = payload.system, .tools = payload.tools })).bytes);
    for (payload.messages[0..count]) |message| hash.update((try raw(a, message)).bytes);
    if (reply) |message| hash.update((try raw(a, message)).bytes);
    var digest: [32]u8 = undefined;
    hash.final(&digest);
    return digest;
}
fn checkpointFor(a: Allocator, opts: Options, full: Payload, reply: msg.Message) !?Checkpoint {
    if (reply.role != .assistant or (reply.stopReason != .stop and reply.stopReason != .toolUse) or reply.responseModel != null) return null;
    const id = reply.responseId orelse return null;
    if (id.len == 0 or id.len > 256 or !eq(reply.model orelse "", opts.model) or !eq(reply.provider orelse "", opts.provider)) return null;
    var projection: Projection = .{ .a = a, .opts = opts, .downgrade = false };
    try projection.assistant(reply);
    if (projection.messages.items.len != 1) return null;
    var checkpoint = Checkpoint{
        .count = full.messages.len + 1,
        .hash = try fingerprint(a, opts, full, full.messages.len, projection.messages.items[0]),
        .len = id.len,
    };
    @memcpy(checkpoint.reply[0..id.len], id);
    return checkpoint;
}

pub const Rejection = struct {
    status: u16,
    category: Bytes,
    message: Bytes,
    code: ?Bytes = null,

    fn strictLimit(self: Rejection) bool {
        if (self.status != 400 or !eq(self.category, "invalid_request_error")) return false;
        return common.strictLimit(self.message);
    }
    fn lostThread(self: Rejection) bool {
        const code = self.code orelse return false;
        for ([_]Bytes{ "thread_not_found", "thread_already_continued", "thread_continue_in_flight", "thread_fingerprint_mismatch" }) |known| {
            if (eq(code, known)) return true;
        }
        return false;
    }
};
pub const Stream = struct {
    ctx: *anyopaque,
    read: *const fn (*anyopaque, Allocator, *const Cancel) anyerror!msg.Message,
    close: *const fn (*anyopaque) void,
};
pub const Open = union(enum) { rejected: Rejection, accepted: Stream, sse: @import("https.zig").Reader };
pub const Transport = struct {
    ctx: *anyopaque,
    /// Only a provider HTTP rejection is .rejected. Hook and transport errors propagate directly.
    open: *const fn (*anyopaque, Bytes, *const Cancel) anyerror!Open,
};

pub fn run(arena: Allocator, opts: Options, history: []const msg.Entry, session: ?*Session, transport: Transport, cancel: *const Cancel) !msg.Message {
    try cancel.check();
    var lease = if (session) |owner| try owner.claim() else Lease{};
    var checkpoint: ?Checkpoint = null;
    defer if (session) |owner| owner.commit(lease, checkpoint);
    var retried_thread = false;
    var downgrade = false;
    while (true) {
        try cancel.check();
        var scratch = std.heap.ArenaAllocator.init(std.heap.c_allocator);
        defer scratch.deinit();
        const a = scratch.allocator();
        var projection: Projection = .{ .a = a, .opts = opts, .downgrade = downgrade, .checkpoint_count = if (lease.previous) |prior| prior.count else null };
        const full = try projection.build(history);
        var payload = full;
        if (session != null and opts.threads and !lease.no_threads) {
            payload.thread = .{ .type = .create };
            if (lease.previous) |*prior| {
                if (full.messages.len > prior.count and eq(projection.checkpoint_id orelse "", prior.reply[0..prior.len]) and
                    std.mem.eql(u8, &prior.hash, &try fingerprint(a, opts, full, prior.count, null)))
                {
                    payload.thread = .{ .type = .@"continue", .previous_message_id = try a.dupe(u8, prior.reply[0..prior.len]) };
                    payload.messages = full.messages[prior.count..];
                    payload.system = null;
                    payload.tools = null;
                }
            }
        }
        lease.previous = null;
        const body = (try raw(a, payload)).bytes;
        try cancel.check();
        switch (try transport.open(transport.ctx, body, cancel)) {
            .sse => |reader| {
                defer reader.close(reader.ctx);
                var decoder = Decoder.init(arena, opts);
                defer decoder.deinit();
                while (!decoder.done) {
                    try cancel.check();
                    const chunk = try reader.next(reader.ctx, cancel) orelse break;
                    try decoder.feed(chunk);
                }
                try cancel.check();
                const answer = try decoder.finish();
                if (payload.thread != null) checkpoint = checkpointFor(a, opts, full, answer) catch null;
                return answer;
            },
            .accepted => |stream| {
                defer stream.close(stream.ctx);
                try cancel.check();
                const answer = try stream.read(stream.ctx, arena, cancel);
                try cancel.check();
                if (payload.thread != null) checkpoint = checkpointFor(a, opts, full, answer) catch null;
                return answer;
            },
            .rejected => |failure| {
                try cancel.check();
                if (payload.thread != null and !retried_thread) {
                    if (eq(failure.code orelse "", "thread_unsupported_request")) {
                        retried_thread = true;
                        lease.no_threads = true;
                        continue;
                    }
                    if (payload.thread.?.type == .@"continue" and failure.lostThread()) {
                        retried_thread = true;
                        continue;
                    }
                }
                if (!downgrade and projection.preferred and failure.strictLimit()) {
                    downgrade = true;
                    continue;
                }
                return error.AnthropicRejected;
            },
        }
    }
}
