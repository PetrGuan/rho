//! Only a transport-confirmed refusal can opt a turn into another attempt.
// Pi ai/src/utils/retry.ts:187-210 and coding-agent/core/agent-session.ts:4045-4095 (MIT, Earendil Inc.).
const std = @import("std");
const os = @import("platform.zig");
const Clock = @import("runtime.zig").Clock;
const msg = @import("protocol/message.zig");
const wire = @import("protocol/wire.zig");
const limits = @import("limits.zig");
const Allocator = std.mem.Allocator;

pub const Policy = struct {
    enabled: bool = false,
    maxRetries: u8 = 3,
    baseDelayMs: u32 = 2000,
    maxAgentDelayMs: u32 = 60000,
    maxRetryDelayMs: u32 = 60000,

    /// attempted excludes the original request. Never shorten an explicit server delay.
    pub fn delay(self: Policy, attempted: u8, server: ?u32) ?u32 {
        const floor = server orelse return null;
        if (!self.enabled or attempted >= self.maxRetries or attempted >= 8 or floor > 3600000) return null;
        if (self.maxRetryDelayMs != 0 and floor > self.maxRetryDelayMs) return null;
        const local = @min(@as(u64, self.baseDelayMs) << @intCast(attempted), self.maxAgentDelayMs);
        return @max(floor, @as(u32, @intCast(local)));
    }
};

pub fn wait(clock: Clock, ms: u32, cancel: *const os.Cancel) !void {
    const deadline = try std.math.add(i64, clock.now(), ms);
    while (true) {
        try cancel.check();
        const remaining = deadline -| clock.now();
        if (remaining <= 0) return;
        try clock.sleep(clock.ctx, @intCast(@min(remaining, 25)));
    }
}

/// Resolve the complete group before any omission. A reused ID in a later
/// assistant batch is not a result of this attempt.
pub fn targets(a: Allocator, entries: []const msg.Entry, attempt: usize) ![]const usize {
    if (attempt >= entries.len or entries[attempt].hidden) return error.MissingSource;
    const assistant = entries[attempt].message;
    if (assistant.role != .assistant or (assistant.stopReason != .@"error" and assistant.stopReason != .length)) return error.InvalidRecoveryAttempt;
    var list: std.ArrayList(usize) = .empty;
    try list.append(a, attempt);
    for (entries[attempt + 1 ..], attempt + 1..) |item, i| {
        const m = item.message;
        if (m.role == .assistant) break;
        if (m.role != .toolResult or item.hidden or item.detached_result) continue;
        for (assistant.content) |part| {
            if (part != .call or !std.mem.eql(u8, part.call.id, m.toolCallId orelse "")) continue;
            try limits.check(list.items.len, 1, limits.max.blocks + 1);
            try list.append(a, i);
            break;
        }
    }
    return list.items;
}

pub fn memoryEdit(a: Allocator, items: []const msg.Entry, session: [32]u8, i: usize) !wire.Raw {
    const target = items[i].edit_of orelse return error.MissingSource;
    if (target >= i) return error.MissingSource;
    var buf: [32]u8 = undefined;
    return .{ .bytes = try wire.encode(a, .{ .type = .context_edit, .id = try items[i].memoryId(a, session, i + 1), .parentId = try items[i - 1].memoryId(a, session, i), .timestamp = try os.timestampMs(&buf, items[i].message.timestamp), .targetId = try items[target].memoryId(a, session, target + 1), .replacement = std.json.Value.null }) };
}

pub fn omitMemory(gpa: Allocator, a: Allocator, history: *msg.History, session: [32]u8, indices: []const usize) ![]const wire.Raw {
    const first = history.entries.items.len;
    const raw = try a.alloc(wire.Raw, indices.len);
    errdefer while (history.entries.items.len > first) history.undoAppend();
    for (indices, first.., raw) |target, n, *row| {
        if (target >= first or history.entries.items[target].hidden) return error.MissingSource;
        _ = history.append(gpa, .{ .role = .custom, .timestamp = os.nowMs(.REALTIME) }) catch |err| return if (err == error.LimitExceeded) error.HistoryLimitExceeded else err;
        history.entries.items[n].edit_of = target;
        row.* = try memoryEdit(a, history.entries.items, session, n);
    }
    for (first..history.entries.items.len) |i| history.hide(i);
    return raw;
}

test "a recovery group stops at the next assistant, even when a tool ID repeats" {
    const t = std.testing;
    var pool = std.heap.ArenaAllocator.init(t.allocator);
    defer pool.deinit();
    var history: msg.History = .{};
    defer history.deinit(t.allocator);
    const call = msg.Block{ .call = .{ .id = "same", .name = "read", .arguments = .{ .bytes = "{}" } } };
    for (0..2) |_| {
        _ = try history.append(t.allocator, .{ .role = .assistant, .content = &.{call}, .stopReason = .length });
        _ = try history.append(t.allocator, .{ .role = .toolResult, .toolCallId = "same" });
        _ = try history.append(t.allocator, .{ .role = .toolResult, .toolCallId = "different" });
    }
    try t.expectEqualSlices(usize, &.{ 0, 1 }, try targets(pool.allocator(), history.entries.items, 0));
    try t.expectEqualSlices(usize, &.{ 3, 4 }, try targets(pool.allocator(), history.entries.items, 3));
}

test "fake clock: exponential delays, independent server floor and cancellation" {
    const t = std.testing;
    const Timer = struct {
        now: i64 = 900,
        cancel: os.Cancel = .{},
        stop_at: i64 = 99999,
        fn read(p: ?*anyopaque) i64 {
            const timer: *@This() = @ptrCast(@alignCast(p.?));
            return timer.now;
        }
        fn sleep(p: ?*anyopaque, ms: u32) !void {
            const timer: *@This() = @ptrCast(@alignCast(p.?));
            timer.now += ms;
            if (timer.now >= timer.stop_at) timer.cancel.stop();
        }
    };
    var timer: Timer = .{};
    const clock: Clock = .{ .ctx = &timer, .get = Timer.read, .sleep = Timer.sleep };
    var policy: Policy = .{ .maxRetries = 4, .baseDelayMs = 40, .maxAgentDelayMs = 90, .maxRetryDelayMs = 200 };
    try t.expect(policy.delay(0, 0) == null);
    policy.enabled = true;
    try t.expect(policy.delay(0, null) == null and policy.delay(0, 201) == null);
    for ([_]u32{ 40, 80, 90, 130 }, 0..) |expected, i| {
        const delay = policy.delay(@intCast(i), if (i == 3) 130 else 0).?;
        try t.expectEqual(expected, delay);
        const before = timer.now;
        try wait(clock, delay, &timer.cancel);
        try t.expectEqual(before + expected, timer.now);
    }
    try t.expect(policy.delay(4, 0) == null);
    timer.stop_at = timer.now + 25;
    try t.expectError(error.Aborted, wait(clock, 1000, &timer.cancel));
    try t.expectEqual(timer.stop_at, timer.now);
}
