//! Separate candidate and Interactions protocols. Pi ai/src/api/google-{generative-ai,vertex,interactions}.ts
//! (MIT, Earendil Inc.).
const std = @import("std");
const google = @import("google.zig");
const wire = @import("../protocol/wire.zig");
const msg = @import("../protocol/message.zig");
const limits = @import("../limits.zig");
const stream = @import("block_stream.zig");
const common = @import("replay_common.zig");
const raw = common.raw;
const eq = common.eq;
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
const Value = std.json.Value;
pub const Api = enum { generative, vertex, interactions };
pub const Auth = union(enum) { google_key, vertex_key, vertex_adc: struct { project: Bytes, location: Bytes }, ultra };
pub const Route = struct { api: Api, auth: Auth, base_url: Bytes, options: google.Options };
pub const Prepared = struct { url: Bytes, auth: Auth, body: Bytes, decoder: State.Options };
pub const Decoder = stream.Stream(State);

fn segment(s: Bytes) !Bytes {
    if (s.len == 0 or s.len > 256 or eq(s, ".") or eq(s, "..")) return error.InvalidGooglePath;
    for (s) |c| if (!std.ascii.isAlphanumeric(c) and std.mem.findScalar(u8, "-_.", c) == null) return error.InvalidGooglePath;
    return s;
}

/// The host supplies the registered HTTPS origin including the API version.
pub fn prepare(a: Allocator, route: Route, history: []const msg.Entry) !Prepared {
    const base = try @import("https.zig").base(route.base_url);
    var opts = route.options;
    const model = try segment(opts.model);
    if (route.api != .vertex and eq(opts.api(), "google-vertex")) return error.WrongAccountRoute;
    const url = switch (route.api) {
        .generative => if (route.auth == .google_key) try a.print("{s}/models/{s}:streamGenerateContent?alt=sse", .{ base, model }) else return error.WrongAccountRoute,
        .vertex => blk: {
            opts.vertex = true;
            opts.provider = "google-vertex";
            const path = switch (route.auth) {
                .vertex_key => base,
                .vertex_adc => |env| try a.print("{s}/projects/{s}/locations/{s}", .{ base, try segment(env.project), try segment(env.location) }),
                else => return error.WrongAccountRoute,
            };
            break :blk try a.print("{s}/publishers/google/models/{s}:streamGenerateContent?alt=sse", .{ path, model });
        },
        .interactions => blk: {
            if (route.auth != .ultra) return error.WrongAccountRoute;
            opts.provider = "google-ai-ultra";
            break :blk try a.print("{s}/interactions:createPerUserQuota", .{base});
        },
    };
    return .{
        .url = url,
        .auth = route.auth,
        .body = if (route.api == .interactions) try steps(a, opts, history) else try google.request(a, opts, history),
        .decoder = .{ .api = route.api, .model = model, .provider = opts.provider },
    };
}
fn steps(a: Allocator, opts: google.Options, history: []const msg.Entry) !Bytes {
    var system: std.ArrayList(Bytes) = .empty;
    var input: common.Blocks = .empty;
    var tools: common.Blocks = .empty;
    var batch = common.Batch{};
    var budget: usize = limits.max.record - limits.max.frame;
    for ((try msg.replay(a, history)).items) |d| {
        try tools.append(a, try raw(a, .{ .type = "function", .name = d.name, .description = d.description, .parameters = try common.object(a, d.parameters) }));
    }
    for (history) |entry| {
        if (entry.hidden or entry.detached_result) continue;
        const m = entry.message;
        if (m.role == .system) {
            for (m.content) |b| try system.append(a, b.visibleText() orelse return error.InvalidSystemBlock);
            continue;
        }
        if (m.role != .toolResult) try batch.boundary();
        if (m.role == .assistant) {
            if (m.stopReason == .aborted or m.stopReason == .@"error") continue;
            const same = eq(m.api orelse "", "google-interactions") and eq(m.provider orelse "", opts.provider) and eq(m.model orelse "", opts.model) and m.responseModel == null;
            var signed = false;
            for (m.content) |b| switch (b) {
                .text, .signed_text => if (try common.nonblank(b.visibleText().?)) try input.append(a, try raw(a, .{
                    .type = "model_output",
                    .content = .{.{ .type = "text", .text = b.visibleText().? }},
                })),
                .thinking => |thought| {
                    if (!same or thought.redacted == true) continue;
                    const signature = thought.thinkingSignature orelse continue;
                    if (!try common.nonblank(signature)) continue;
                    signed = true;
                    try input.append(a, try raw(a, .{ .type = "thought", .signature = signature, .summary = if (thought.thinking.len == 0) null else try raw(a, .{.{ .type = "text", .text = thought.thinking }}) }));
                },
                .call => |call| {
                    if (m.stopReason == .length) {
                        try batch.skip(a, call.id);
                        continue;
                    }
                    if (m.stopReason != .toolUse or call.argumentsError != null or call.id.len == 0) return error.InvalidToolCall;
                    if (!signed) return error.MissingThoughtSignature;
                    const id = try batch.addMapped(a, call, call.id);
                    try input.append(a, try raw(a, .{ .type = "function_call", .id = id, .name = call.name, .arguments = try common.object(a, call.arguments) }));
                },
                .image => return error.InvalidAssistantBlock,
            };
            continue;
        }
        const call = if (m.role == .toolResult) try batch.answer(m) orelse continue else null;
        var parts: common.Blocks = .empty;
        var text: std.ArrayList(Bytes) = .empty;
        var pictures = false;
        if (m.summary) |s| try parts.append(a, try raw(a, .{ .type = "text", .text = s }));
        for (try common.projected(a, opts, m, &budget)) |b| switch (b) {
            .text => |s| {
                try text.append(a, s);
                try parts.append(a, try raw(a, .{ .type = "text", .text = s }));
            },
            .image => |image| {
                pictures = true;
                try parts.append(a, try raw(a, .{ .type = "image", .mime_type = image.mimeType, .data = image.data }));
            },
            else => return error.InvalidUserBlock,
        };
        if (call) |c| {
            try input.append(a, try raw(a, .{ .type = "function_result", .call_id = c.id, .name = c.name, .is_error = m.isError, .result = if (pictures) try raw(a, parts.items) else try raw(a, try std.mem.join(a, "\n", text.items)) }));
        } else if (parts.items.len != 0) try input.append(a, try raw(a, .{ .type = "user_input", .content = parts.items }));
    }
    try batch.boundary();
    const thinking = if (opts.thinking) |level| level != .off else false;
    return (try raw(a, .{
        .model = opts.model,
        .stream = true,
        .store = false,
        .input = input.items,
        .system_instruction = if (system.items.len == 0) null else try std.mem.join(a, "\n\n", system.items),
        .tools = if (tools.items.len == 0) null else @as(?[]const wire.Raw, tools.items),
        .generation_config = if (!thinking and opts.max_tokens == null) null else try raw(a, .{
            .thinking_level = if (thinking) @as(?Bytes, @tagName(opts.thinking.?)) else null,
            .thinking_summaries = if (thinking) @as(?Bytes, "auto") else null,
            .max_output_tokens = opts.max_tokens,
        }),
    })).bytes;
}

fn required(v: Value, name: Bytes) !Bytes {
    return try wire.str(v, name) orelse error.InvalidGoogleEvent;
}
fn field(v: Value, name: Bytes) Value {
    return wire.field(v, name) orelse .null;
}

pub const State = struct {
    pub const Options = struct { api: Api, model: Bytes, provider: Bytes };
    api: Api,
    b: stream.Builder,
    m: msg.Message,
    calls: usize = 0,
    received: bool = false,
    current: ?google.Part = null,

    fn flush(self: *State) !void {
        const part = self.current orelse return;
        const slot = try self.b.add(self.b.blocks.items.len, part.block());
        try self.b.close(slot);
        self.current = null;
    }

    pub fn init(a: Allocator, opts: Options) State {
        return .{ .api = opts.api, .b = .{ .arena = a }, .m = .{
            .role = .assistant,
            .provider = opts.provider,
            .model = opts.model,
            .stopReason = .pending,
            .api = switch (opts.api) {
                .generative => "google-generative-ai",
                .vertex => "google-vertex",
                .interactions => "google-interactions",
            },
        } };
    }
    pub fn endMarker(self: *State) !void {
        if (self.api == .interactions) return error.MissingInteractionCompleted;
        if (self.m.stopReason == .pending) return error.MissingFinishReason;
    }
    fn usage(self: *State, v: Value) !void {
        if (v == .null) return;
        if (v != .object) return error.InvalidUsage;
        const steps_api = self.api == .interactions;
        const cached = try wire.number(v, if (steps_api) "total_cached_tokens" else "cachedContentTokenCount") orelse 0;
        const prompt = try wire.number(v, if (steps_api) "total_input_tokens" else "promptTokenCount") orelse 0;
        const thought = try wire.number(v, if (steps_api) "total_thought_tokens" else "thoughtsTokenCount") orelse 0;
        const output = try wire.number(v, if (steps_api) "total_output_tokens" else "candidatesTokenCount") orelse 0;
        self.m.usage = .{
            .input = prompt -| cached,
            .cacheRead = cached,
            .reasoning = thought,
            .output = try std.math.add(u64, output, thought),
            .totalTokens = try wire.number(v, if (steps_api) "total_tokens" else "totalTokenCount") orelse 0,
        };
    }
    pub fn event(self: *State, tmp: Allocator, _: Bytes, data: Bytes) !bool {
        const doc = try wire.parse(tmp, data);
        if (doc != .object) return error.InvalidGoogleEvent;
        if (field(doc, "error") != .null) return error.ProviderError;
        self.received = true;
        if (self.api == .interactions) return self.interaction(doc);
        if (wire.field(doc, "event_type") != null) return error.InvalidGoogleEvent;
        try self.usage(field(doc, "usageMetadata"));
        if (try wire.str(doc, "responseId")) |id| if (id.len != 0 and self.m.responseId == null) {
            self.m.responseId = try self.b.arena.dupe(u8, id);
        };
        if (try wire.str(field(doc, "promptFeedback"), "blockReason")) |reason| {
            self.m.stopReason = .@"error";
            self.m.rawStopReason = try self.b.arena.dupe(u8, reason);
            self.m.errorMessage = try self.b.arena.print("Google prompt blocked: {s}", .{reason});
            return true;
        }
        const choices = field(doc, "candidates");
        if (choices == .null) return false;
        if (choices != .array or choices.array.items.len > 1) return error.InvalidCandidates;
        if (choices.array.items.len == 0) return false;
        if (self.m.stopReason != .pending) return error.DataAfterFinish;
        const candidate = choices.array.items[0];
        if ((try wire.number(candidate, "index") orelse 0) != 0) return error.InvalidCandidates;
        const parts = field(field(candidate, "content"), "parts");
        if (parts != .null) {
            if (parts != .array) return error.InvalidGoogleEvent;
            const Span = struct { functionCall: ?struct { args: ?wire.Span = null } = null };
            const Frame = struct { candidates: []const struct { content: struct { parts: []const Span } } };
            const frame = try std.json.parseFromSliceLeaky(Frame, tmp, data, .{ .ignore_unknown_fields = true });
            for (parts.array.items, frame.candidates[0].content.parts, 0..) |part, span, position| {
                // Only the first part in a later chunk can continue the preceding part.
                if (position != 0) try self.flush();
                const call = field(part, "functionCall");
                const sig = try wire.str(part, "thoughtSignature");
                if (call != .null) {
                    try self.flush();
                    const id = try wire.str(call, "id") orelse try tmp.print("call_{d}", .{self.calls});
                    const slot = try self.b.tool(self.b.blocks.items.len, id, try required(call, "name"));
                    self.calls += 1;
                    if (sig) |s| self.b.blocks.items[slot.index].call.thoughtSignature = try self.b.arena.dupe(u8, s);
                    if (wire.field(call, "args")) |args| if (args != .object) return error.InvalidToolArguments;
                    const args = span.functionCall.?.args;
                    try self.b.append(slot, .arguments, if (args) |value| value.bytes else "{}");
                    try self.b.close(slot);
                } else {
                    const thought = field(part, "thought");
                    if (thought != .null and thought != .bool) return error.InvalidGoogleEvent;
                    const text = try wire.str(part, "text") orelse if (sig != null) "" else return error.UnsupportedGooglePart;
                    const thinking = thought == .bool and thought.bool;
                    if (text.len == 0 and sig == null) continue;
                    if (self.current) |part_state| {
                        if (part_state.thought != thinking or (sig != null and sig.?.len != 0 and part_state.retained.items.len != 0 and !eq(sig.?, part_state.retained.items))) try self.flush();
                    }
                    if (self.current == null) self.current = .{};
                    try self.current.?.append(self.b.arena, text, thinking, sig);
                }
            }
        }
        if (try wire.str(candidate, "finishReason")) |reason| {
            self.m.rawStopReason = try self.b.arena.dupe(u8, reason);
            self.m.stopReason = if (eq(reason, "STOP")) (if (self.calls == 0) .stop else .toolUse) else if (eq(reason, "MAX_TOKENS") or eq(reason, "CONTINUATION")) .length else .@"error";
            if (self.m.stopReason == .@"error") self.m.errorMessage = try self.b.arena.print("Provider stopped with: {s}", .{reason});
        }
        return false;
    }
    fn interaction(self: *State, doc: Value) !bool {
        const event_type = try required(doc, "event_type");
        const b = &self.b;
        if (eq(event_type, "interaction.completed")) {
            const result = field(doc, "interaction");
            const status = try required(result, "status");
            self.m.rawStopReason = try b.arena.dupe(u8, status);
            if (try wire.str(result, "id")) |id| self.m.responseId = try b.arena.dupe(u8, id);
            try self.usage(field(result, "usage"));
            self.m.stopReason = if (eq(status, "completed")) .stop else if (eq(status, "requires_action")) .toolUse else if (eq(status, "incomplete")) .length else .@"error";
            if (self.m.stopReason == .@"error") self.m.errorMessage = try b.arena.print("Interaction ended with status {s}", .{status});
            return true;
        }
        if (eq(event_type, "error")) return error.ProviderError;
        if (!std.mem.startsWith(u8, event_type, "step.")) return false;
        const index = try wire.number(doc, "index") orelse return error.MissingBlock;
        if (eq(event_type, "step.start")) {
            if (b.slots.items.len != 0 and index <= b.slots.items[b.slots.items.len - 1].key) return error.InvalidStepOrder;
            const step = field(doc, "step");
            const kind = try required(step, "type");
            if (eq(kind, "thought")) {
                const slot = try b.add(index, .{ .thinking = .{ .thinking = "" } });
                if (try wire.str(step, "signature")) |s| try b.append(slot, .signature, s);
            } else if (eq(kind, "model_output")) {
                _ = try b.add(index, .{ .text = "" });
            } else if (eq(kind, "function_call")) {
                _ = try b.tool(index, try required(step, "id"), try required(step, "name"));
            } else return error.UnsupportedInteractionStep;
            return false;
        }
        const slot = b.find(index) orelse return error.MissingBlock;
        if (eq(event_type, "step.stop")) {
            try b.close(slot);
            return false;
        }
        if (!eq(event_type, "step.delta")) return error.InvalidGoogleEvent;
        const delta = field(doc, "delta");
        const kind = try required(delta, "type");
        if (eq(kind, "text")) try b.append(slot, .text, try required(delta, "text")) else if (eq(kind, "thought_summary")) try b.append(slot, .thinking, try required(field(delta, "content"), "text")) else if (eq(kind, "thought_signature")) try b.append(slot, .signature, try required(delta, "signature")) else if (eq(kind, "arguments_delta")) try b.append(slot, .arguments, try required(delta, "arguments")) else return error.UnsupportedContentDelta;
        return false;
    }
    pub fn finish(self: *State) !msg.Message {
        if (self.m.stopReason == .pending) {
            if (self.api == .interactions) return error.MissingInteractionCompleted;
            return if (self.received) error.MissingFinishReason else error.EmptyGoogleStream;
        }
        try self.flush();
        for (self.b.slots.items) |slot| if (!slot.closed) return error.UnfinishedBlock;
        if (self.m.stopReason == .toolUse) {
            var signed = false;
            for (self.b.blocks.items) |block| {
                if (block == .thinking and try common.nonblank(block.thinking.thinkingSignature orelse "")) signed = true;
                if (block != .call) continue;
                if (self.api == .interactions and !signed) return error.MissingThoughtSignature;
                if (self.api != .interactions and (google.major(self.m.model.?) orelse 0) >= 3 and google.signature(true, block.call.thoughtSignature) == null) return error.MissingThoughtSignature;
                break;
            }
        }
        try self.b.finish(self.m.stopReason.?, true);
        self.m.content = self.b.blocks.items;
        return self.m;
    }
};
