//! Explicit barriers for session preflight, finalization and nested usage attribution.
const std = @import("std");
const t = std.testing;
const session = @import("session.zig");
const msg = @import("protocol/message.zig");
const events = @import("protocol/events.zig");
const tools = @import("tools/runner.zig");
const rt = @import("runtime.zig");
const os = @import("platform.zig");
const chat = @import("providers/chat.zig");
const Bytes = []const u8;
const initial: msg.Message = .{ .role = .user, .content = &.{.{ .text = "initial" }} };

const Race = struct {
    s: *session.Session,
    gate: rt.Gate = .{},
    reached: usize = 0,
    released: usize = 0,
    calls: usize = 0,
    failure: ?anyerror = null,

    fn stopAt(self: *Race, step: usize) void {
        self.gate.lock();
        defer self.gate.unlock();
        self.reached = step;
        self.gate.wake();
        while (self.released < step) self.gate.wait();
    }
    fn wait(self: *Race, step: usize) void {
        self.gate.lock();
        defer self.gate.unlock();
        while (self.reached < step) self.gate.wait();
    }
    fn release(self: *Race, step: usize) void {
        self.gate.lock();
        defer self.gate.unlock();
        self.released = step;
        self.gate.wake();
    }
    fn input(p: ?*anyopaque, _: msg.Message, _: *const os.Cancel) !void {
        const self: *Race = @ptrCast(@alignCast(p.?));
        self.stopAt(1);
    }
    fn auth(p: *anyopaque, _: chat.Model, cancel: *const os.Cancel) !void {
        const self: *Race = @ptrCast(@alignCast(p));
        self.stopAt(2);
        try cancel.check();
    }
    fn send(p: *anyopaque, r: session.Request, _: *chat.Decoder) !?msg.Message {
        const self: *Race = @ptrCast(@alignCast(p));
        self.calls += 1;
        if (self.calls == 1) try t.expect(std.mem.find(u8, r.body, "steered") == null);
        if (self.calls < 3) try t.expect(std.mem.find(u8, r.body, "followed") == null);
        return .{ .role = .assistant, .stopReason = .stop, .content = &.{.{ .text = "ok" }} };
    }
    fn run(self: *Race) void {
        _ = self.s.prompt(initial) catch |err| {
            self.failure = err;
        };
    }
};

test "both preflight barriers reserve the run; rejection cannot consume queued work or block navigation" {
    for ([_]bool{ false, true }) |cancel| {
        var s: session.Session = undefined;
        var race: Race = .{ .s = &s };
        defer race.gate.deinit();
        s = .{ .gpa = t.allocator, .cwd = "/", .system = "system", .registry = &.{}, .model = .{ .id = "m" }, .provider = .{ .ctx = &race, .check = Race.auth, .send = Race.send }, .hooks = .{ .ctx = &race, .preflight = Race.input } };
        defer s.deinit();
        const thread = try std.Thread.spawn(.{}, Race.run, .{&race});
        {
            defer thread.join();
            defer race.release(2);
            race.wait(1);
            try t.expectError(error.Busy, s.prompt(initial));
            try t.expectError(error.Busy, s.reset());
            try t.expect(try s.submit(.{ .role = .user, .content = &.{.{ .text = "steered" }} }, .steer) == null);
            race.release(1);
            race.wait(2);
            try t.expectError(error.Busy, s.prompt(initial));
            try t.expect(try s.submit(.{ .role = .user, .content = &.{.{ .text = "followed" }} }, .follow_up) == null);
            try t.expectEqual(2, s.pendingCount());
            if (cancel) s.abort();
        }
        try t.expect(!s.busy());
        if (cancel) {
            try t.expectEqual(error.Aborted, race.failure.?);
            try t.expectEqual(0, race.calls);
            try t.expectEqual(0, s.history.entries.items.len);
            try t.expectEqual(2, s.pendingCount());
        } else {
            try t.expect(race.failure == null);
            try t.expectEqual(3, race.calls);
            const messages = try s.history.snapshot(t.allocator);
            defer t.allocator.free(messages);
            for ([_]Bytes{ "initial", "steered", "followed" }, 0..) |text, i| try t.expectEqualStrings(text, messages[1 + 2 * i].message.content[0].text);
        }
        try s.reset();
        try t.expectEqual(0, s.pendingCount());
    }
}

const Meter = struct {
    s: *session.Session,
    requests: usize = 0,
    turns: usize = 0,
    usage_seen: usize = 0,
    fn send(p: *anyopaque, r: session.Request, d: *chat.Decoder) !?msg.Message {
        const self: *Meter = @ptrCast(@alignCast(p));
        self.requests += 1;
        if (self.requests == 1 or self.requests == 3) {
            try d.feed(
                \\data: {"choices":[{"delta":{"tool_calls":[{"index":0,"id":"root","function":{"name":"meter","arguments":"{\"n\":1}"}}]},"finish_reason":"tool_calls"}]}
            );
            return null;
        }
        if (self.requests == 2) {
            const first = std.mem.find(u8, r.body, "result-of-meter").?;
            const note = std.mem.find(u8, r.body, "hook-note").?;
            const listener = std.mem.find(u8, r.body, "listener-note").?;
            try t.expect(first < note and note < listener);
        }
        return .{ .role = .assistant, .stopReason = .stop, .content = &.{.{ .text = "done" }} };
    }
    fn execute(_: tools.Context, v: std.json.Value) !rt.Result {
        const n: u64 = @intCast(v.object.get("n").?.integer);
        return .{ .text = "result-of-meter", .usage = .{ .input = n, .totalTokens = n, .reasoning = if (n == 3) 1 else null, .cost = .{ .total = @floatFromInt(n), .totalFromProvider = n != 2 } } };
    }
    fn after(p: ?*anyopaque, inv: tools.Invocation, _: rt.Result) !tools.Patch {
        const self: *Meter = @ptrCast(@alignCast(p.?));
        if (self.requests != 1) return .{};
        const n = inv.args.object.get("n").?.integer;
        if (n < 3) {
            const call: msg.Call = .{ .id = if (n == 1) "child" else "grandchild", .name = "meter", .arguments = .{ .bytes = if (n == 1) "{\"n\":2}" else "{\"n\":3}" } };
            const value = try inv.child(call);
            try t.expectEqual(@as(u64, if (n == 1) 5 else 3), value.usage.?.input);
            try t.expectError(error.InvalidChildId, inv.child(call));
        }
        return .{};
    }
    fn finish(p: ?*anyopaque, m: msg.Message, results: []const msg.Entry) !session.Decision {
        const self: *Meter = @ptrCast(@alignCast(p.?));
        self.turns += 1;
        try t.expectEqual(self.turns, self.requests);
        if (m.stopReason == .toolUse) {
            try t.expectEqual(1, results.len);
            const usage = results[0].message.usage.?;
            try t.expectEqual(@as(u64, if (self.turns == 1) 6 else 1), usage.input);
            try t.expectEqual(usage.input, usage.totalTokens);
            try t.expectEqual(@as(f64, @floatFromInt(usage.input)), usage.cost.?.total);
            try t.expectEqual(self.turns != 1, usage.cost.?.totalFromProvider.?);
            if (self.turns == 1) {
                try t.expectEqual(1, usage.reasoning.?);
                try self.s.deferCustom(&.{.{ .text = "hook-note" }});
                return .again; // natural tool continuation already satisfies this request
            }
            try t.expect(usage.reasoning == null);
        }
        if (self.requests == 2) {
            try self.s.queue(.follow_up, initial);
            return .end;
        }
        return .normal;
    }
    fn listen(p: *anyopaque, e: events.Event) !void {
        const self: *Meter = @ptrCast(@alignCast(p));
        if (e.type == .tool_execution_end) {
            self.usage_seen += 1;
            try t.expectEqualStrings("root", e.toolCallId.?);
            try t.expectEqual(@as(u64, if (self.usage_seen == 1) 6 else 1), e.usage.?.input);
        }
        if (e.type == .turn_end and self.turns == 1) {
            try t.expectEqual(.toolResult, self.s.history.entries.getLast().message.role);
            const cap = @import("limits.zig").max.blocks;
            const many: [cap + 1]msg.Block = @splat(.{ .text = "listener-note" });
            try t.expectError(error.LimitExceeded, self.s.deferCustom(&many));
            try self.s.deferCustom(many[0..cap]);
        }
    }
};

test "nested tokens are charged once, notes follow all results and explicit end preserves queued input" {
    const registry = [_]tools.Tool{.{ .declaration = .{ .name = "meter", .description = "counts", .parameters = .{ .bytes = "{\"type\":\"object\",\"properties\":{\"n\":{\"type\":\"integer\"}}}" } }, .execute = Meter.execute }};
    var s: session.Session = undefined;
    var m: Meter = .{ .s = &s };
    s = .{ .gpa = t.allocator, .cwd = "/", .system = "test", .registry = &registry, .model = .{ .id = "meter" }, .provider = .{ .ctx = &m, .send = Meter.send }, .hooks = .{ .ctx = &m, .finishTurn = Meter.finish }, .tool_hooks = .{ .ctx = &m, .after = Meter.after } };
    const trace = @import("telemetry.zig");
    var spans: [10]trace.Record = undefined;
    var blocks: [2]trace.Block = undefined;
    var memory = trace.Memory.init(&spans, &blocks);
    defer memory.deinit();
    defer s.deinit();
    s.trace = memory.context();
    try s.bind(.{ .listeners = &.{.{ .ctx = &m, .notify = Meter.listen }} });
    _ = try s.prompt(initial);
    try t.expectEqual(2, m.requests);
    try t.expectEqual(1, s.pendingCount());
    const messages = try s.history.snapshot(t.allocator);
    defer t.allocator.free(messages);
    try t.expectEqual(@import("limits.zig").max.blocks, messages[5].message.content.len);
    try t.expectError(error.NotAtTurnBoundary, s.deferCustom(&.{}));
    _ = try s.continueRun();
    try t.expectEqual(4, m.requests);
    try t.expectEqual(2, m.usage_seen);
    try t.expectEqual(0, s.pendingCount());
    var rows: [10]trace.Record = undefined;
    var parts: [2]trace.Block = undefined;
    const snapshot = try memory.snapshot(&rows, &parts);
    try t.expectEqual(0, snapshot.dropped);
    try t.expectEqual(10, snapshot.spans.len);
    for (snapshot.spans, [_]usize{ 0, 1, 1, 3, 4, 1, 0, 7, 7, 7 }, [_]trace.Kind{ .run, .request, .tool, .tool, .tool, .request, .run, .request, .tool, .request }) |row, parent, kind| {
        try t.expectEqual(kind, row.kind);
        try t.expectEqual(parent, row.parent);
        try t.expect(row.status != null and row.meter == null);
    }
    var pool = std.heap.ArenaAllocator.init(t.allocator);
    defer pool.deinit();
    const stats = try @import("session_stats.zig").collect(pool.allocator(), &s);
    try t.expectEqual(1, stats.costBreakdown.len);
    try t.expectEqual(7, stats.costBreakdown[0].cost.float);
    try t.expectEqual(7, stats.costBreakdown[0].tokens);
    try t.expect(!stats.costBreakdown[0].totalFromProvider);
    const capped = msg.Usage.combine(.{ .input = std.math.maxInt(i64) }, .{ .input = 1 }).?;
    try t.expect(capped.overflowed.?);
    try t.expectEqual(std.math.maxInt(i64), capped.input);
}
