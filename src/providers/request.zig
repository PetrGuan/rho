//! A request is borrowed only until send returns. Standalone summaries and cache
//! refreshes share the same credential, session and terminal checks as a turn.
const std = @import("std");
const os = @import("../platform.zig");
const rt = @import("../runtime.zig");
const msg = @import("../protocol/message.zig");
const chat = @import("chat.zig");
const Session = @import("../session.zig").Session;
const telemetry = @import("../telemetry.zig");
const routing = @import("../models/virtual.zig");
const Bytes = []const u8;
const Allocator = std.mem.Allocator;

pub const Dispatch = struct {
    clock: rt.Clock,
    due: i64,
    latest: i64,

    pub fn check(self: Dispatch) !void {
        const now = self.clock.now();
        if (now < self.due or now > self.latest) return error.CacheDeadlineMissed;
    }
};

pub const Grant = @import("../auth/key.zig").Grant;
pub const Payload = struct { body: Bytes, history: []const msg.Entry = &.{} };
pub const Request = struct {
    body: Bytes,
    credential: ?Bytes,
    cancel: *os.Cancel,
    dispatch: ?Dispatch = null,
    history: []const msg.Entry = &.{},
    summary: bool = false,
};
pub const Provider = struct {
    ctx: *anyopaque,
    /// The host chooses the wire protocol after resolving the current account.
    projects_history: bool = false,
    native_calls: bool = false,
    /// Borrow request data for the duration of this call. Null means finish the SSE stream.
    send: *const fn (*anyopaque, Request, *chat.Decoder) anyerror!?msg.Message,
    /// Verify availability without issuing a request; resolve request credentials later.
    check: ?*const fn (*anyopaque, chat.Model, *const os.Cancel) anyerror!void = null,
    credential: ?*const fn (*anyopaque, chat.Model, *const os.Cancel) anyerror!?Grant = null,
};

/// Failures of the host itself are not a model refusal, even inside a routing callback.
pub fn fatal(err: anyerror) bool {
    return switch (err) {
        error.OutOfMemory, error.WriteFailed, error.OutputStalled, error.RunChannelFailed => true,
        error.WriteOutcomeUnknown, error.AppliedButCleanupFailed, error.StagingCleanupFailed, error.ProcessOutcomeUnknown => true,
        error.SessionWriteOutcomeUnknown, error.SessionSyncFailed, error.SessionChanged, error.SessionClosed, error.SessionCloseFailed, error.SessionReadFailed => true,
        else => false,
    };
}

pub fn check(s: *Session, model: chat.Model) !void {
    if (model.virtual or routing.registered(s.router, model.provider, model.id)) return error.UnroutedVirtualModel;
    const verify = s.provider.check orelse return;
    const setup = s.trace.start(.setup);
    verify(s.provider.ctx, model, &s.cancel) catch |err| {
        setup.end(if (err == error.Aborted) .aborted else .@"error");
        return err;
    };
    setup.end(.ok);
}

const recovery = @import("../recovery.zig");
const Source = union(enum) { request: recovery.Policy, summary: Payload, warm: struct { body: Bytes, window: Dispatch } };
const Receipt = struct { usage: ?msg.Usage, uncertain: bool };

pub fn send(s: *Session, arena: Allocator, decoder: *chat.Decoder, source: Source) !msg.Message {
    decoder.trace = s.trace.start(switch (source) {
        .request => .request,
        .summary => .summary,
        .warm => .warm,
    });
    defer decoder.trace = .{};
    var direct: ?Receipt = null;
    const delivered = switch (source) {
        .request => |policy| turn(s, arena, decoder, policy, &direct),
        .summary => |payload| deliver(s, decoder, payload, true, null, &direct),
        .warm => |w| deliver(s, decoder, .{ .body = w.body }, false, w.window, &direct),
    };
    // Resolve cancellation once for both the caller and the span. A failed refresh always
    // reports the transport error; a turn also preserves a broken output stream.
    const answer: anyerror!msg.Message = delivered catch |err| blk: {
        if (source == .warm or fatal(err)) break :blk err;
        break :blk if (s.cancel.stopped()) error.Aborted else err;
    };
    if (decoder.trace.active()) {
        const receipt = direct orelse Receipt{
            .usage = if (decoder.has_usage) decoder.usage else null,
            .uncertain = decoder.request_sent and !decoder.terminated(),
        };
        // turn already checked cancellation after delivery. A later abort belongs to the run.
        const cancelled = source != .request and s.cancel.stopped();
        decoder.trace.result(telemetry.Status.outcome(answer, cancelled), receipt.usage, receipt.uncertain);
    }
    return answer;
}

fn turn(s: *Session, arena: Allocator, decoder: *chat.Decoder, policy: recovery.Policy, receipt: *?Receipt) !msg.Message {
    if (s.warming) |w| w.plan = null;
    try s.cancel.check();
    const history = try s.history.visible(arena);
    const transformed = if (s.hooks.transform) |f| try f(s.hooks.ctx, arena, history) else history;
    var model = decoder.model;
    if (policy.enabled and policy.maxTokens != null) model.output_limit = policy.limit((try recovery.contextEstimate(s, arena, transformed, model)).tokens);
    decoder.model.output_limit = model.output_limit;
    const body = if (s.provider.projects_history) "" else try @import("chat_context.zig").project(arena, model, transformed, if (policy.enabled) &decoder.usage else null);
    const start = if (s.warming != null) s.clock.now() else 0;
    const answer = try deliver(s, decoder, .{ .body = body, .history = transformed }, false, null, receipt);
    try s.cancel.check();
    if (s.warming) |w| if (decoder.input_known and !s.provider.projects_history) w.remember(s, start, model, history, body, answer);
    return answer;
}

fn deliver(s: *Session, decoder: *chat.Decoder, payload: Payload, summary: bool, dispatch: ?Dispatch, receipt: *?Receipt) !msg.Message {
    try s.cancel.check();
    if (decoder.model.virtual or routing.registered(s.router, decoder.model.provider, decoder.model.id)) return error.UnroutedVirtualModel;
    const grant = if (s.provider.credential) |get| try get(s.provider.ctx, decoder.model, &s.cancel) else null;
    defer if (grant) |key| key.deinit();
    const credential = if (grant) |key| key.value() else null;
    // A backoff or slow projection can outlive the original session file identity.
    if (s.journal) |j| try j.check();
    try s.cancel.check();
    if (dispatch) |window| {
        if (credential != null or s.model.virtual or !std.mem.eql(u8, decoder.model.provider, "local")) return error.InvalidCacheRoute;
        try window.check();
    }
    // A successful transport return must flush the final SSE frame even if
    // cancellation races it. Callers check cancellation before using content.
    const direct = try s.provider.send(s.provider.ctx, .{
        .body = payload.body,
        .credential = credential,
        .cancel = &s.cancel,
        .dispatch = dispatch,
        .history = if (s.provider.projects_history) payload.history else &.{},
        .summary = summary,
    }, decoder);
    if (direct) |response| {
        var answer = response;
        if (answer.role != .assistant or answer.stopReason == null or answer.stopReason == .pending) return error.InvalidDirectResponse;
        if (answer.stopReason == .toolUse) {
            if (!s.provider.native_calls or summary or dispatch != null or s.model.virtual or decoder.started or answer.requestOutcomeUnknown == true) return error.InvalidDirectResponse;
            try validateCalls(decoder.scratch, answer.content);
        } else for (answer.content) |b| if (b == .call) return error.InvalidDirectResponse;
        if (routing.enabled and s.model.virtual) {
            const model = decoder.model;
            const api = @import("chat_context.zig").api;
            if (!std.mem.eql(u8, answer.provider orelse model.provider, model.provider) or !std.mem.eql(u8, answer.api orelse api, api)) return error.InvalidDirectResponse;
            if (answer.model) |id| if (answer.responseModel == null and !std.mem.eql(u8, id, model.id)) {
                answer.responseModel = id;
            };
            answer.provider = model.provider;
            answer.model = model.id;
            answer.api = api;
        }
        // A direct receipt, even after start(), isn't an SSE snapshot. A late abort can still discard the answer.
        if (decoder.trace.active()) receipt.* = .{ .usage = answer.usage, .uncertain = answer.requestOutcomeUnknown == true };
        return answer;
    }
    return decoder.finish();
}

fn validateCalls(gpa: Allocator, content: []const msg.Block) !void {
    const limits = @import("../limits.zig");
    const wire = @import("../protocol/wire.zig");
    try limits.check(0, content.len, limits.max.blocks);
    var bytes: usize = 0;
    var found = false;
    for (content, 0..) |block, i| {
        if (block != .call) continue;
        const call = block.call;
        if (call.argumentsError != null or call.id.len == 0 or call.id.len > 1024 or call.name.len == 0 or call.name.len > 1024 or
            !std.unicode.utf8ValidateSlice(call.id) or !std.unicode.utf8ValidateSlice(call.name)) return error.InvalidToolCall;
        for (content[0..i]) |previous| if (previous == .call and std.mem.eql(u8, previous.call.id, call.id)) return error.DuplicateToolId;
        try limits.check(bytes, call.arguments.bytes.len, limits.max.record);
        bytes += call.arguments.bytes.len;
        var scratch = std.heap.ArenaAllocator.init(gpa);
        defer scratch.deinit();
        if (try wire.parse(scratch.allocator(), call.arguments.bytes) != .object) return error.InvalidToolArguments;
        found = true;
    }
    if (!found) return error.MissingToolCall;
}
