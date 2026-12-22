//! A trusted, local router picks one physical catalog entry for one request.
//! Pi core/{virtual-models,model-runtime,agent-session}.ts (MIT, Earendil Inc.).
const std = @import("std");
const os = @import("../platform.zig");
const msg = @import("../protocol/message.zig");
const wire = @import("../protocol/wire.zig");
const chat = @import("../providers/chat_context.zig");
const request = @import("../providers/request.zig");
const Policy = @import("../recovery.zig").Policy;
const Session = @import("../session.zig").Session;
const state = @import("../store/route_state.zig");
const Allocator = std.mem.Allocator;
const Bytes = []const u8;

pub const enabled = !@hasDecl(@import("root"), "omit_virtual") or !@import("root").omit_virtual;
pub const api = "rho-virtual";
pub const Reason = enum { user, continuation, retry, direct };

pub const Target = struct {
    id: Bytes,
    contextWindow: u32,
    maxTokens: ?u32 = null,
    maxThinking: msg.Thinking = .max,
    images: bool = true,
    available: bool = true,
    virtual: bool = false,
};
pub const Query = struct {
    selected: chat.Model,
    reason: Reason,
    messages: []const msg.Entry,
    previous: ?msg.Message,
    failed: ?msg.Message,
    state: ?wire.Raw,
    cancel: *const os.Cancel,
};
pub const Decision = struct { id: Bytes, thinking: msg.Thinking, state: ?wire.Raw = null };

/// Keep the validated catalog immutable until all sessions and their workers have finished.
pub const Router = struct {
    id: Bytes,
    targets: []const Target,
    ctx: *anyopaque,
    route: *const fn (*anyopaque, Allocator, Query) anyerror!Decision,

    pub fn validate(self: Router) !void {
        if (!msg.validModel(self.id) or self.targets.len == 0 or self.targets.len > 128) return error.InvalidRouter;
        for (self.targets, 0..) |target, i| {
            if (!msg.validModel(target.id) or std.mem.eql(u8, target.id, self.id) or target.contextWindow == 0 or target.maxTokens == 0) return error.InvalidRouter;
            for (self.targets[0..i]) |prior| if (std.mem.eql(u8, target.id, prior.id)) return error.InvalidRouter;
        }
    }
    fn physical(self: Router, id: Bytes) !Target {
        if (std.mem.eql(u8, self.id, id)) return error.RecursiveModelRoute;
        for (self.targets) |target| {
            if (!std.mem.eql(u8, target.id, id)) continue;
            if (target.virtual) return error.RecursiveModelRoute;
            return target;
        }
        return error.UnknownPhysicalModel;
    }
    fn known(self: Router, m: msg.Message) bool {
        if (!std.mem.eql(u8, m.provider orelse "", "local") or !std.mem.eql(u8, m.api orelse "", chat.api)) return false;
        _ = self.physical(m.model orelse return false) catch return false;
        return true;
    }
    fn previous(self: Router, items: []const msg.Entry) ?msg.Message {
        var it = std.mem.reverseIterator(items);
        while (it.next()) |entry| {
            const m = entry.message;
            if (m.role == .assistant and m.stopReason != .@"error" and m.stopReason != .aborted) return if (self.known(m)) m else null;
        }
        return null;
    }
};

pub const Binding = struct {
    model: chat.Model,
    policy: Policy,
    pending: ?wire.Raw = null,

    pub fn selected(s: *const Session) Binding {
        return .{ .model = s.model, .policy = s.compaction };
    }
    fn bind(s: *const Session, target: Target, level: msg.Thinking) Binding {
        var policy = s.compaction;
        policy.contextWindow = target.contextWindow;
        const limit = if (s.model.output_limit) |n| @min(n, target.maxTokens orelse n) else target.maxTokens;
        if (limit) |max| policy.maxTokens = @min(policy.maxTokens orelse max, max);
        return .{ .model = .{
            .id = target.id,
            .provider = "local",
            .thinking = @tagName(if (@backingInt(level) <= @backingInt(target.maxThinking)) level else target.maxThinking),
            .require_finish = s.model.require_finish,
            .images = if (target.images) s.model.images else .blocked,
            .output_limit = limit,
        }, .policy = policy };
    }
    /// Querying usage never invokes the router. Errors do not replace the last physical window.
    pub fn context(s: *const Session, items: []const msg.Entry) Binding {
        if (enabled and s.model.virtual) if (s.router) |r| {
            if (r.previous(items)) |m| {
                const target = r.physical(m.model.?) catch unreachable;
                return bind(s, target, std.meta.stringToEnum(msg.Thinking, m.thinkingLevel orelse "off") orelse .off);
            }
        };
        return selected(s);
    }
};

pub fn registered(router: ?*const Router, provider: Bytes, id: Bytes) bool {
    return enabled and router != null and std.mem.eql(u8, provider, "local") and std.mem.eql(u8, router.?.id, id);
}

pub fn selection(router: ?*const Router, provider: Bytes, id: Bytes, saved: ?@import("../store/transcript.zig").Saved, explicit: bool) !bool {
    const active = registered(router, provider, id);
    if (saved) |branch| try branch.checkRouting(provider, id, active, explicit);
    return active;
}

fn reason(items: []const msg.Entry) Reason {
    var it = std.mem.reverseIterator(items);
    while (it.next()) |entry| switch (entry.message.role) {
        .assistant => break,
        .user => return .user,
        else => {},
    };
    return .continuation;
}

fn memorySelection(s: *const Session) !@import("../store/transcript.zig").Saved {
    const items = s.history.entries.items;
    if (s.model.virtual and s.history.first_openai != null) return error.ExplicitModelRequired;
    if (s.history.selection) |i| {
        if (i >= items.len or (items[i].memory != .model_change and items[i].memory != .thinking_level_change)) return error.InvalidSavedModel;
        const m = items[i].message;
        const provider = std.meta.stringToEnum(msg.ProviderId, m.provider orelse "") orelse return error.InvalidSavedModel;
        return .{ .model = m.model, .provider = provider, .has_openai = provider == .openai, .virtual = std.mem.eql(u8, m.api orelse "", api) };
    }
    // Plain local sessions have no selection records. A newly registered router must
    // not silently reinterpret an earlier literal response of the same name.
    if (s.model.virtual) {
        var cursor = std.mem.reverseIterator(items);
        while (cursor.next()) |entry| {
            if (entry.message.role != .assistant) continue;
            const provider = std.meta.stringToEnum(msg.ProviderId, entry.message.provider orelse "");
            return .{ .model = entry.message.model, .provider = provider, .has_openai = provider == .openai };
        }
    }
    return .{};
}

pub fn checkSelection(s: *const Session) !void {
    const active = registered(s.router, s.model.provider, s.model.id);
    if (!s.model.virtual and active) return error.UnroutedVirtualModel;
    if (s.model.virtual and (!active or s.warming != null)) return error.VirtualModelUnavailable;
    const saved = if (s.journal) |j| j.saved else if (enabled) try memorySelection(s) else return;
    try saved.checkRouting(s.model.provider, s.model.id, s.model.virtual, s.explicitRoute(s.model.id));
}

pub fn choose(s: *Session, a: Allocator, direct: bool, failed: ?msg.Message) !Binding {
    try checkSelection(s);
    if (!s.model.virtual) return .selected(s);
    if (!enabled) return error.VirtualModelUnavailable;
    try s.cancel.check();
    const router = s.router.?;
    if (direct) try router.validate();
    const items = try s.history.visible(a);
    const prior = if (direct) null else try state.latest(s, a);
    const route = router.route(router.ctx, a, .{
        .selected = s.model,
        .reason = if (direct) .direct else if (failed != null) .retry else reason(items),
        .previous = router.previous(items),
        .failed = if (failed != null and router.known(failed.?)) failed else null,
        .messages = items,
        .state = prior,
        .cancel = &s.cancel,
    }) catch |err| return switch (err) {
        error.OutOfMemory, error.Aborted => err,
        else => error.ModelRoutingFailed,
    };
    try s.cancel.check();
    const target = try router.physical(route.id);
    if (!target.available) return error.PhysicalModelUnavailable;
    var result = Binding.bind(s, target, route.thinking);
    if (!direct and result.policy.enabled) try result.policy.validate();
    if (!direct) request.check(s, result.model) catch |err| return switch (err) {
        error.OutOfMemory, error.Aborted => err,
        else => error.PhysicalModelUnavailable,
    };
    try s.cancel.check();
    if (!direct) if (route.state) |next| {
        result.pending = try state.update(s, a, prior, next);
    };
    return result;
}

fn answerBytes(gpa: Allocator, model: chat.Model) !usize {
    return msg.Entry.ownedSize(gpa, .{ .role = .assistant, .provider = model.provider, .api = chat.api, .model = model.id, .thinkingLevel = model.thinking, .stopReason = .stop, .rawStopReason = "stop" });
}

/// The queue must be admitted before routing. Account for the largest possible physical identity.
pub fn reserveAnswer(s: *const Session, answer: chat.Model) !usize {
    var bytes = try answerBytes(s.gpa, answer);
    if (enabled and answer.virtual) if (s.router) |router| {
        for (router.targets) |target| {
            if (!target.available or target.virtual) continue;
            const longest = Binding.bind(s, target, .minimal); // longest spelling unless clamped to off
            bytes = @max(bytes, try answerBytes(s.gpa, longest.model));
        }
    };
    return bytes;
}

pub fn requireAnswer(s: *Session, model: chat.Model) !void {
    if (s.journal) |j| try j.requireRows(1);
    try @import("../store/memory.zig").require(s.history.bytes, 0, try answerBytes(s.gpa, model));
}

pub fn compactBefore(s: *Session, a: Allocator, target: Binding, trigger: ?usize, base: *usize) !bool {
    const recovery = @import("../recovery.zig");
    if (!target.policy.enabled or !try recovery.threshold(s, a, target)) return false;
    const rows = s.history.entries.items;
    const start = if (base.* < rows.len) rows[base.*].source else null;
    const outcome = try recovery.compact(s, .threshold, .{ .routed = trigger }, target);
    try s.cancel.check();
    switch (outcome) {
        .nothing => return false,
        .failed => return error.AutoCompactionFailed,
        .committed => {},
    }
    // A disk checkpoint replaces the projection. Rebase the agent_end slice by source, not ordinal.
    if (s.journal != null) {
        base.* = s.history.entries.items.len;
        if (start) |first| for (s.history.entries.items, 0..) |entry, i| {
            if (entry.message.role != .compactionSummary and entry.source != null and entry.source.? >= first) {
                base.* = i;
                break;
            }
        };
    }
    return true;
}

fn rejected(err: anyerror) bool {
    return switch (err) {
        error.InvalidRouteState, error.ModelRoutingFailed, error.VirtualModelUnavailable, error.UnknownPhysicalModel, error.RecursiveModelRoute, error.PhysicalModelUnavailable, error.InvalidCompactionSettings => true,
        else => false,
    };
}

/// No decoder, credential or request span exists for an invalid route.
pub fn failure(s: *Session, err: anyerror) !msg.Message {
    if (!rejected(err) and err != error.Aborted) return err;
    const m = msg.Message{ .role = .assistant, .provider = s.model.provider, .model = s.model.id, .api = api, .thinkingLevel = s.model.thinking, .timestamp = os.nowMs(.REALTIME), .stopReason = if (err == error.Aborted) .aborted else .@"error", .errorMessage = @errorName(err) };
    try s.sink.emit(.{ .type = .message_start, .message = m });
    return m;
}
