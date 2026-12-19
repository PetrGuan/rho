//! Exercise cancellation at real event boundaries, not with timing-dependent sleeps.
const std = @import("std");
const t = std.testing;
const msg = @import("protocol/message.zig");
const events = @import("protocol/events.zig");
const wire = @import("protocol/wire.zig");
const rt = @import("runtime.zig");
const os = @import("platform.zig");
const tools = @import("tools/runner.zig");
const chat = @import("providers/chat.zig");
const session = @import("session.zig");
const lim = @import("limits.zig").max;
const Bytes = []const u8;
const trigger: msg.Message = .{ .role = .user, .content = &.{.{ .text = "test" }} };

const Scenario = struct {
    stage: enum { preflight, executing, draining, listener_failure, replace, lost_packet, lost_settlement },
    s: *session.Session,
    gate: rt.Gate = .{},
    arrived: bool = false,
    release: bool = false,
    tools_started: usize = 0,
    tools_finished: usize = 0,
    starts: usize = 0,
    ends: usize = 0,
    settled: usize = 0,
    order: usize = 0,
    failure: ?anyerror = null,

    fn from(ctx: ?*anyopaque) *Scenario {
        return @ptrCast(@alignCast(ctx.?));
    }
    fn send(_: *anyopaque, _: session.Request, d: *chat.Decoder) !?msg.Message {
        try d.feed(
            \\data: {"choices":[{"delta":{"tool_calls":[{"index":0,"id":"op","function":{"name":"busy","arguments":"{}"}}]},"finish_reason":"tool_calls"}]}
        );
        return null;
    }
    fn execute(ctx: tools.Context, _: std.json.Value) !rt.Result {
        const self = from(ctx.ctx);
        if (self.stage == .listener_failure) {
            for (0..lim.events + 10) |_| try ctx.update("stream");
            return error.ExpectedCancellation;
        }
        try ctx.update("progress");
        if (self.stage == .lost_packet or self.stage == .lost_settlement) return error.WriteOutcomeUnknown;
        if (self.stage == .executing or self.stage == .replace) {
            self.gate.lock();
            while (!self.release) self.gate.wait();
            self.gate.unlock();
            try ctx.cancel.check();
            return error.ExpectedCancellation;
        }
        return .{ .text = "finished", .terminate = true };
    }
    fn observe(ctx: *anyopaque, event: events.Event) !void {
        const self = from(ctx);
        try t.expectEqual(0, self.order);
        self.order = 1;
        switch (event.type) {
            .agent_start => {
                if (self.stage == .preflight) self.s.abort();
            },
            .message_start => {
                try t.expectEqual(event.message.?.role, self.s.progress.streaming.?);
                if (event.message.?.role == .assistant) self.starts += 1;
            },
            .message_end => {
                try t.expect(self.s.progress.streaming == null);
                if (event.message.?.role == .assistant) self.ends += 1;
            },
            .tool_execution_start => {
                try t.expectEqual(1, self.s.progress.pending);
                try t.expectEqualStrings("op", self.s.progress.ids[0]);
                self.tools_started += 1;
            },
            .tool_execution_update => {
                if (self.stage == .listener_failure) return error.ListenerFailed;
                if (self.stage == .lost_packet) return error.WriteFailed;
                if (self.stage == .executing) self.s.abort();
                self.gate.lock();
                self.arrived = true;
                if (self.stage != .replace) self.release = true;
                self.gate.wake();
                self.gate.unlock();
            },
            .tool_execution_end => {
                try t.expectEqual(0, self.s.progress.pending);
                try t.expectEqual(self.stage != .draining, event.isError.?);
                self.tools_finished += 1;
            },
            .agent_end => {
                try t.expect(self.s.busy());
                if (self.stage == .draining) self.s.abort();
            },
            .agent_settled => {
                try t.expect(event.aborted.?);
                self.settled += 1;
                if (self.stage == .lost_settlement) return error.WriteFailed;
            },
            else => {},
        }
    }
    fn second(ctx: *anyopaque, _: events.Event) !void {
        const self = from(ctx);
        try t.expectEqual(1, self.order);
        self.order = 0;
    }
    fn run(self: *Scenario) void {
        _ = self.s.prompt(trigger) catch |err| {
            self.failure = err;
        };
    }
};

test "preflight, worker and terminal-drain aborts settle once; failing listener releases producer; replacement waits for old job" {
    for ([_]@FieldType(Scenario, "stage"){ .preflight, .executing, .draining, .listener_failure, .replace, .lost_packet, .lost_settlement }) |stage| {
        var s: session.Session = undefined;
        var ctx: Scenario = .{ .stage = stage, .s = &s };
        defer ctx.gate.deinit();
        const registry = [_]tools.Tool{.{
            .ctx = &ctx,
            .declaration = .{ .name = "busy", .description = "probe", .parameters = .{ .bytes = "{\"type\":\"object\"}" } },
            .execute = Scenario.execute,
        }};
        s = .{ .gpa = t.allocator, .cwd = ".", .system = "test", .model = .{ .id = "local" }, .provider = .{ .ctx = &ctx, .send = Scenario.send }, .registry = &registry };
        defer s.deinit();
        const listeners = [_]events.Listener{ .{ .ctx = &ctx, .notify = Scenario.observe }, .{ .ctx = &ctx, .notify = Scenario.second } };
        try s.bind(.{ .listeners = &listeners });
        if (stage == .replace) {
            const worker = try std.Thread.spawn(.{}, Scenario.run, .{&ctx});
            ctx.gate.lock();
            while (!ctx.arrived) ctx.gate.wait();
            try t.expectError(error.Busy, s.reset());
            s.abort();
            ctx.release = true;
            ctx.gate.wake();
            ctx.gate.unlock();
            s.waitForIdle();
            worker.join();
            try s.reset();
            try t.expectEqual(0, s.history.entries.items.len);
            try t.expectEqual(2, s.generation);
        } else ctx.run();
        try t.expect(!s.busy() and s.progress.streaming == null and s.progress.pending == 0);
        if (stage == .listener_failure) {
            try t.expect(ctx.failure != null and ctx.failure.? == error.ListenerFailed);
            continue;
        }
        if (stage == .lost_packet or stage == .lost_settlement) {
            try t.expectEqual(error.WriteOutcomeUnknown, ctx.failure.?);
            try t.expectEqual(1, ctx.tools_started);
            try t.expectEqual(@as(usize, @intFromBool(stage == .lost_settlement)), ctx.tools_finished);
            continue;
        }
        try t.expect(ctx.failure == null);
        try t.expectEqual(1, ctx.starts);
        try t.expectEqual(1, ctx.ends);
        try t.expectEqual(1, ctx.settled);
        try t.expectEqual(ctx.tools_started, ctx.tools_finished);
        try t.expectEqual(@as(usize, if (stage == .preflight) 0 else 1), ctx.tools_finished);
    }
}

test "byte cap and reserved terminal slots on a full mailbox" {
    const key: rt.Ticket = .{ .generation = 3, .run = 9, .operation = 0 };
    var cancel: os.Cancel = .{};
    try t.expectError(error.LimitExceeded, rt.Mailbox.init(t.allocator, &cancel, key, lim.tasks + 1));
    var box = try rt.Mailbox.init(t.allocator, &cancel, key, lim.tasks);
    defer box.deinit();
    const buf = try t.allocator.alloc(u8, lim.queued_bytes + 1);
    defer t.allocator.free(buf);
    @memset(buf, 0);
    try t.expectError(error.LimitExceeded, box.post(key, buf));
    try box.post(key, buf[0..lim.queued_bytes]);
    for (0..lim.tasks) |i| box.finish(key.at(i), .{ .text = "ok" }, true);
    try t.expectEqual(lim.queued_bytes, box.queued_bytes);
    try t.expectEqual(lim.tasks + 1, box.len);
}

fn memoryFailure(gpa: std.mem.Allocator) !void {
    const key: rt.Ticket = .{ .generation = 1, .run = 1, .operation = 1 };
    var cancel: os.Cancel = .{};
    var box = try rt.Mailbox.init(gpa, &cancel, key, 1);
    defer box.deinit();
    try box.post(key, "one");
    try box.post(key, "two");
    box.finish(key, .{ .text = "closed" }, true);
    var unused: u8 = 0;
    const chain = try wire.encode(gpa, trigger);
    defer gpa.free(chain);
    var s: session.Session = .{ .gpa = gpa, .cwd = ".", .system = "test", .model = .{ .id = "local" }, .provider = .{ .ctx = &unused, .send = Scenario.send } };
    defer s.deinit();
    try s.queue(.steer, trigger);
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    try t.expectEqual(1, (try s.peek(arena.allocator())).len);
}

test "all allocation points in mailbox transfer, output serialization and queued ownership" {
    try t.checkAllAllocationFailures(t.allocator, memoryFailure, .{});
}
