//! Context recovery is separate from transport refusal/backoff. Never replay a saved failure.
// Pi ai/src/{api/simple-options.ts,utils/overflow.ts} and coding-agent/core/agent-session.ts:3226-3520
// Copyright (c) 2026 Earendil Inc. (MIT).
const std = @import("std");
const Session = @import("session.zig").Session;
const Binding = @import("models/virtual.zig").Binding;
const msg = @import("protocol/message.zig");
const events = @import("protocol/events.zig");
const chat = @import("providers/chat.zig");
const planning = @import("store/compaction.zig");
const summary = @import("compaction.zig");
const wire = @import("protocol/wire.zig");
const Allocator = std.mem.Allocator;

pub const Policy = struct {
    enabled: bool = false,
    contextWindow: u32 = 128000,
    reserveTokens: u32 = 16384,
    keepRecentTokens: u32 = 20000,
    maxTokens: ?u32 = null,

    pub fn validate(self: Policy) !void {
        if (self.reserveTokens >= self.contextWindow or self.keepRecentTokens >= self.contextWindow - self.reserveTokens) return error.InvalidCompactionSettings;
    }

    // Keep the original ceiling for classifying the answer, not the request's smaller limit.
    pub fn limit(self: Policy, input: u64) ?u32 {
        const desired = self.maxTokens orelse return null;
        const free = self.contextWindow -| input;
        // The usual 4K floor must not consume an entire small local window.
        const fixed = @min(4096, self.contextWindow / 2);
        const margin = @max(fixed, (input *| 15 +| 99) / 100);
        var room = free -| margin;
        if (room < 32768) room = @min(32768, free -| fixed);
        return @intCast(@min(desired, @max(1, room)));
    }

    pub fn classify(self: Policy, m: msg.Message, model: chat.Model, observed: Observed) ?Action {
        if (!model.same(m) or (m.requestOutcomeUnknown orelse false)) return null;
        if (m.stopReason == .@"error") return if (observed.refused) .recover else null;
        const usage = m.usage orelse return null;
        if (usage.overflowed orelse false) return null;
        const input = usage.input +| usage.cacheRead;
        if (m.stopReason == .stop and observed.input and input > self.contextWindow) return .overflow;
        if (m.stopReason == .length and observed.output) {
            if (observed.input and usage.output == 0 and input *| 100 >= @as(u64, self.contextWindow) * 99) return .recover;
            if (usage.output < (self.maxTokens orelse 0)) return .recover;
        }
        return null;
    }
};

// Fields missing from usage are not measured zeroes. Only the current transfer can prove refusal.
pub const Observed = struct { input: bool = false, output: bool = false, refused: bool = false, retry_after: ?u32 = null };
pub const Action = enum { threshold, overflow, recover };
pub const Outcome = enum { nothing, committed, failed };

pub fn contextEstimate(s: *Session, a: Allocator, items: []const msg.Entry, model: chat.Model) !planning.Estimate {
    var change = s.leaf();
    while (change) |i| {
        if (s.journal) |j| {
            const node = j.index.nodes.items[i];
            switch (node.kind) {
                .compaction, .model_change, .context_edit => break,
                else => change = node.parent,
            }
        } else {
            const kind = s.history.entries.items[i].memory;
            if (kind == .omit or kind == .keep or kind == .model_change) break;
            change = if (i == 0) null else i - 1;
        }
    }
    return planning.contextEstimate(a, items, model, try summary.systemContext(s, a), change, if (s.changing) &s.cancel else null);
}

pub fn threshold(s: *Session, a: Allocator, target: Binding) !bool {
    if (s.history.count() == 0) return false;
    const value = try contextEstimate(s, a, try s.history.visible(a), target.model);
    return value.tokens > target.policy.contextWindow - target.policy.reserveTokens;
}

pub fn exhausted(s: *Session) !void {
    try s.sink.emit(.{ .type = .compaction_end, .reason = .overflow, .aborted = false, .willRetry = false, .errorMessage = "Context recovery failed after one compact-and-retry attempt" });
}

fn publish(change: *Session.Change, inputs: summary.Inputs, recovering: bool, window: u32) !void {
    const cp = try inputs.finish(change.s, change.pool.allocator(), &change.move.history, &change.usage);
    if (recovering) {
        // Omission invalidated prior usage; both sides now use the same estimator.
        if (cp.estimated_after >= inputs.plan.tokensBefore or cp.estimated_after >= window) return error.ContextNotReduced;
    }
    defer change.finishWrite();
    try change.publish(cp);
}

pub const Point = union(enum) {
    before: msg.Message,
    routed: ?usize,
    after: struct { answer: usize, protect: ?usize, forced: bool },
};

/// Resolve the same queue prefix at admission and again under the publication lock.
pub const Reservation = struct {
    base: usize = 0,
    mode: enum { none, initial, steer, pending, forced } = .none,

    pub fn bytesLocked(self: Reservation, s: *Session) usize {
        if (self.mode == .none) return self.base;
        const follow = self.mode == .pending or self.mode == .forced;
        const q = if (follow and s.steering.items.items.len == 0) &s.follow_up else &s.steering;
        const n = if (self.mode == .initial) s.initial_steers else q.items.items.len;
        if (self.mode == .pending and n == 0) return 0;
        var bytes = self.base;
        for (q.items.items[0..if (q.mode == .one) @min(n, 1) else n]) |item| bytes +|= @sizeOf(msg.Entry) + item.pool.queryCapacity();
        return bytes;
    }
    fn initialBytes(self: Reservation, s: *Session) usize {
        if (self.mode == .none) return self.base;
        s.gate.lock();
        defer s.gate.unlock();
        return self.bytesLocked(s);
    }
};

fn memoryReserve(s: *Session, a: Allocator, action: Action, point: Point, answer: chat.Model) !Reservation {
    if (s.journal != null) return .{};
    var result: Reservation = .{};
    if (point == .before) {
        result.mode = .initial;
    } else if (point == .after and action != .recover) {
        if (point.after.protect != null) result.mode = .steer else if (s.history.entries.items[point.after.answer].message.stopReason == .stop) {
            result.mode = if (point.after.forced) .forced else .pending;
        } else return .{};
    }
    const binding = @import("tools/runner.zig").Binding.pin(&s.cwd, &s.writes);
    var batch: std.ArrayList(msg.Message) = .empty;
    try batch.append(a, try msg.Message.text(a, .system, s.system));
    try msg.declare(a, &.{}, &batch, try s.declarations(a, binding));
    if (point == .before) try batch.append(a, point.before);
    result.base = try s.batchBytes(batch.items, answer);
    return result;
}

/// Run inside the prompt's reservation. The response event is also a reader fence:
/// the RPC owner must have finished any borrowed snapshot before the old view is freed.
pub fn compact(s: *Session, action: Action, point: Point, binding: Binding) !Outcome {
    const protect = switch (point) {
        .before => null,
        .after => point.after.protect,
        .routed => point.routed,
    };
    var change: Session.Change = .{ .s = s, .pool = std.heap.ArenaAllocator.init(s.gpa), .action = .{ .compact = "" }, .previous = s.leaf(), .generation = s.generation };
    defer change.dispose();
    const reason: events.Reason = if (action == .threshold) .threshold else .overflow;
    const a = change.pool.allocator();
    // Only a pre-request checkpoint reuses a binding. Other continuations must route again.
    const answer = if (point == .routed) binding.model else s.model;
    change.reservation = try memoryReserve(s, a, action, point, answer);
    const inputs = summary.prepare(s, a, "", protect, change.reservation.initialBytes(s), binding.model) catch |err| switch (err) {
        error.AlreadyCompacted, error.NothingToCompact => return .nothing,
        error.LimitExceeded, error.HistoryLimitExceeded => {
            try s.sink.emit(.{ .type = .compaction_start, .reason = reason });
            try s.sink.emit(.{ .type = .compaction_end, .reason = reason, .aborted = false, .willRetry = false, .errorMessage = if (err == error.LimitExceeded) "SummaryInputTooLarge" else @errorName(err) });
            return .failed;
        },
        else => return err,
    };
    // Checkpoint, restored system and at least one new answer for continuation.
    if (s.journal) |j| {
        if (point == .before) {
            // A pre-prompt checkpoint cannot spend the slots needed for the pending turn.
            s.gate.lock();
            defer s.gate.unlock();
            const queued = if (s.steering.mode == .one) @min(s.initial_steers, 1) else s.initial_steers;
            try j.requireBatch(s.model, s.title, 4 + queued);
        } else if (point == .routed or protect != null) try j.requireBatch(s.model, s.title, 3 + @as(usize, @intFromBool(answer.virtual)));
    }
    try s.sink.emit(.{ .type = .compaction_start, .reason = reason });
    publish(&change, inputs, action == .recover, binding.policy.contextWindow) catch |err| {
        const fatal = switch (err) {
            error.OutOfMemory, error.SessionWriteOutcomeUnknown, error.SessionSyncFailed, error.SessionChanged, error.SessionClosed => true,
            else => false,
        };
        const aborted = err == error.Aborted;
        s.sink.emit(.{ .type = .compaction_end, .reason = reason, .aborted = aborted, .willRetry = false, .errorMessage = if (aborted) null else @errorName(err), .usage = change.usage, .requestOutcomeUnknown = if (s.request_uncertain) true else null }) catch |delivery| return if (fatal) err else delivery;
        if (fatal) return err;
        return .failed;
    };
    // prompt() returns borrowed content even if a trailing note moved the cut past it.
    if (s.journal != null and point == .after) {
        const entry = &change.move.history.entries.items[point.after.answer];
        s.releaseAnswer();
        s.compacted_answer = entry.pool;
        entry.pool = std.heap.ArenaAllocator.init(s.gpa);
    }
    try s.sink.emit(.{ .type = .compaction_end, .reason = reason, .aborted = false, .willRetry = action == .recover and !s.cancel.stopped(), .result = .{ .compaction = wire.Raw{ .bytes = change.reply.data.? } } });
    return .committed;
}

test "overflow compares measured input plus cache and unclipped output on the active model only" {
    const t = std.testing;
    var p: Policy = .{ .enabled = true, .contextWindow = 10000, .reserveTokens = 1000, .keepRecentTokens = 500 };
    const model: chat.Model = .{ .id = "m" };
    const measured: Observed = .{ .input = true, .output = true };
    var m: msg.Message = .{ .role = .assistant, .provider = "local", .model = "m", .api = @import("providers/chat_context.zig").api, .stopReason = .stop, .usage = .{ .input = 9900, .cacheRead = 100, .cacheWrite = 3000 } };
    try t.expect(p.classify(m, model, measured) == null);
    m.usage.?.input += 1;
    try t.expectEqual(Action.overflow, p.classify(m, model, measured).?);
    m.stopReason = .length;
    m.usage.?.input = 9799;
    try t.expect(p.classify(m, model, measured) == null);
    m.usage.?.input += 1;
    try t.expectEqual(Action.recover, p.classify(m, model, measured).?);
    try t.expect(p.classify(m, model, .{ .input = true }) == null);
    p.maxTokens = 8192;
    m.usage.?.output = p.limit(5000).?;
    try t.expectEqual(904, m.usage.?.output);
    try t.expectEqual(Action.recover, p.classify(m, model, measured).?);
    try t.expect(p.classify(m, .{ .id = "other" }, measured) == null);
    m.usage.?.output = 8192;
    try t.expect(p.classify(m, model, measured) == null);
    m.stopReason = .@"error";
    m.errorMessage = "context_length_exceeded";
    try t.expect(p.classify(m, model, .{}) == null);
    try t.expectEqual(Action.recover, p.classify(m, model, .{ .refused = true }).?);
    m.requestOutcomeUnknown = true;
    try t.expect(p.classify(m, model, .{ .refused = true }) == null);
}
