const std = @import("std");
const t = std.testing;
const rt = @import("runtime.zig");
const trace = @import("telemetry.zig");
const Session = @import("session.zig").Session;
const Decision = @import("session.zig").Decision;
const Request = @import("session.zig").Request;
const msg = @import("protocol/message.zig");
const chat = @import("providers/chat.zig");
const events = @import("protocol/events.zig");
const wire = @import("protocol/wire.zig");
const cli = @import("cli.zig");
const os = @import("platform.zig");
const attachments = @import("attachments.zig");
const tools = @import("tools/runner.zig");
const Bytes = []const u8;
const Allocator = std.mem.Allocator;

const text_response = "data: {\"choices\":[{\"delta\":{\"content\":\"ok\"},\"finish_reason\":\"stop\"}]}\n\n";
const read_response =
    \\data: {"choices":[{"delta":{"tool_calls":[{"index":0,"id":"read-id","function":{"name":"read","arguments":"{\"path\":"}}]}}]}
    \\
    \\data: {"choices":[{"delta":{"tool_calls":[{"index":0,"function":{"arguments":"\"README.md\"}"}}]},"finish_reason":"tool_calls"}]}
;
const first_batch =
    \\data: {"choices":[{"delta":{"tool_calls":[{"index":0,"id":"one","function":{"name":"probe","arguments":"{}"}},{"index":1,"id":"two","function":{"name":"probe","arguments":"{"}}]}}]}
    \\
    \\
;
const prompt: msg.Message = .{ .role = .user, .content = &.{.{ .text = "test" }} };

const Harness = struct {
    mode: enum { ok, direct, fail, fail_late, read, abort, bad, queue, block_end } = .ok,
    input: Bytes = "",
    calls: usize = 0,
    auth: usize = 0,
    transforms: usize = 0,
    updates: usize = 0,
    assistant_starts: usize = 0,
    assistant_ends: usize = 0,
    turns: usize = 0,
    ends: usize = 0,
    settlements: usize = 0,
    results: usize = 0,
    finishes: usize = 0,
    stop: bool = false,
    gate: rt.Gate = .{},
    blocked: bool = false,
    release: bool = false,
    returned: bool = false,
    wait_returned: bool = false,

    fn get(p: ?*anyopaque) *Harness {
        return @ptrCast(@alignCast(p.?));
    }
    fn transform(p: ?*anyopaque, _: Allocator, entries: []const msg.Entry) ![]const msg.Entry {
        const self = get(p);
        self.transforms += 1;
        if (self.transforms == 1 and self.mode == .read) {
            try t.expectEqual(.custom, entries[entries.len - 1].message.role);
        }
        return entries;
    }
    fn credential(p: *anyopaque, _: chat.Model, _: *const os.Cancel) !?@import("providers/request.zig").Grant {
        const self = get(p);
        self.auth += 1;
        try t.expectEqual(self.transforms, self.auth);
        return .{ .runtime = if (self.auth == 1) "fixture-token-a" else "fixture-token-b" };
    }
    fn send(p: *anyopaque, r: Request, d: *chat.Decoder) anyerror!?msg.Message {
        const self = get(p);
        self.calls += 1;
        try t.expectEqual(self.calls, self.auth);
        try t.expectEqualStrings(if (self.calls == 1) "fixture-token-a" else "fixture-token-b", r.credential.?);
        try t.expect(std.mem.find(u8, r.body, "fixture-token-") == null);
        switch (self.mode) {
            .read => {
                if (self.calls == 1) {
                    try t.expect(std.mem.find(u8, r.body, "\"role\":\"user\"") != null);
                    try d.feed(read_response);
                    return null;
                }
                try t.expectEqual(2, self.calls);
                try t.expectEqual(1, std.mem.count(u8, r.body, "\"role\":\"tool\""));
                try t.expect(std.mem.find(u8, r.body, "\"tool_call_id\":\"read-id\"") != null);
            },
            .fail => return error.ProviderFailed,
            .fail_late => {
                try d.start();
                return error.ProviderFailed;
            },
            .abort => return error.Aborted,
            .direct => return .{ .role = .assistant, .stopReason = .stop, .content = &.{.{ .text = "final" }} },
            .bad => {
                try d.feed(self.input);
                return null;
            },
            else => {},
        }
        try d.feed(text_response);
        return null;
    }
    fn finish(p: ?*anyopaque, _: msg.Message, results: []const msg.Entry) !Decision {
        const self = get(p);
        self.finishes += 1;
        if (self.mode == .read and self.finishes == 1) {
            try t.expectEqual(1, results.len);
            try t.expectEqual(1, self.results);
        }
        return if (self.stop) .end else .normal;
    }
    fn onEvent(p: *anyopaque, e: events.Event) !void {
        const self = get(p);
        switch (e.type) {
            .message_start => if (e.message.?.role == .assistant) {
                self.assistant_starts += 1;
            },
            .message_update => self.updates += 1,
            .message_end => switch (e.message.?.role) {
                .assistant => self.assistant_ends += 1,
                .toolResult => self.results += 1,
                else => {},
            },
            .turn_end => {
                self.turns += 1;
                try t.expectEqual(self.finishes, self.turns);
            },
            .agent_end => {
                self.ends += 1;
                if (self.mode == .block_end) {
                    self.gate.lock();
                    self.blocked = true;
                    self.gate.wake();
                    while (!self.release) self.gate.wait();
                    self.gate.unlock();
                }
            },
            .agent_settled => self.settlements += 1,
            else => {},
        }
    }
    fn make(self: *Harness, a: Allocator) Session {
        return .{ .gpa = a, .cwd = ".", .model = .{ .id = "fake", .thinking = "medium" }, .system = "system", .provider = .{ .ctx = self, .send = send, .credential = credential }, .hooks = .{ .ctx = self, .transform = transform, .finishTurn = finish } };
    }
};

test "continueRun after a memory cut protects the newly queued follow-up, not the checkpoint" {
    const Peer = struct {
        n: usize = 0,
        fn send(ctx: *anyopaque, r: Request, d: *chat.Decoder) !?msg.Message {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.n += 1;
            const old: [2000]u8 = @splat('A');
            if (self.n == 3) return error.ContextLengthExceeded;
            if (self.n == 5) {
                try t.expect(std.mem.find(u8, r.body, "follow-up") != null);
                try t.expect(std.mem.find(u8, r.body, old[0..200]) == null);
            }
            try d.feed(if (self.n == 1) "data: {\"choices\":[{\"delta\":{\"content\":\"" ++ &old ++ "\"},\"finish_reason\":\"stop\"}]}\n\n" else text_response);
            return null;
        }
    };
    var peer: Peer = .{};
    var s: Session = .{ .gpa = t.allocator, .cwd = "/", .model = .{ .id = "m" }, .system = "s", .compaction = .{ .enabled = true, .keepRecentTokens = 1 }, .provider = .{ .ctx = &peer, .send = Peer.send } };
    defer s.deinit();
    _ = try s.prompt(prompt);
    {
        var job = try Session.Change.init(&s, .{ .compact = "" });
        defer job.deinit();
        try job.prepare();
        const result = try job.apply();
        defer result.deinit(s.gpa);
    }
    try s.queue(.follow_up, .{ .role = .user, .content = &.{.{ .text = "follow-up" }} });
    const answer = try s.continueRun();
    try t.expectEqual(5, peer.n);
    try t.expectEqual(msg.Stop.stop, answer.stopReason.?);
}

test "memory checkpoint admission covers the smallest owned row and the actual recovery continuation" {
    const cap = @import("limits.zig").max.history;
    const large: [4096]u8 = @splat('S');
    const input: [12000]u8 = @splat('X');
    const Peer = struct {
        s: *Session = undefined,
        n: usize = 0,
        room: usize = 0,
        end: bool = false,
        fn observe(ctx: *anyopaque, e: events.Event) !void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (e.type == .entry_appended) self.s.history.bytes = cap - self.room;
            if (e.type == .compaction_end) {
                self.end = true;
                try t.expectEqual(false, e.willRetry.?);
                try t.expectEqualStrings("HistoryLimitExceeded", e.errorMessage.?);
            }
        }
        fn send(ctx: *anyopaque, _: Request, d: *chat.Decoder) !?msg.Message {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.n += 1;
            if (self.n == 2) return error.ContextLengthExceeded;
            try d.feed(if (self.n == 3) "data: {\"choices\":[{\"delta\":{\"content\":\"" ++ &large ++ "\"},\"finish_reason\":\"stop\"}]}\n\n" else text_response);
            return null;
        }
    };
    var peer: Peer = .{};
    var s: Session = .{ .gpa = t.allocator, .cwd = "/", .model = .{ .id = "m" }, .system = "s", .compaction = .{ .enabled = true, .keepRecentTokens = 1 }, .provider = .{ .ctx = &peer, .send = Peer.send } };
    defer s.deinit();
    peer.s = &s;
    const listeners = [_]events.Listener{.{ .ctx = &peer, .notify = Peer.observe }};
    try s.bind(.{ .listeners = &listeners });
    _ = try s.prompt(.{ .role = .user, .content = &.{.{ .text = &input }} });
    {
        const used = s.history.bytes;
        defer s.history.bytes = used;
        s.history.bytes = cap - @sizeOf(msg.Entry);
        var job = try Session.Change.init(&s, .{ .compact = "" });
        defer job.deinit();
        try t.expectError(error.HistoryLimitExceeded, job.prepare());
        try t.expectEqual(1, peer.n);
    }
    const candidate = try msg.Entry.init(t.allocator, .{ .role = .compactionSummary, .summary = &large, .details = .{ .bytes = "{\"readFiles\":[],\"modifiedFiles\":[]}" } });
    defer candidate.pool.deinit();
    peer.room = @sizeOf(msg.Entry) + candidate.pool.queryCapacity();
    _ = try s.prompt(prompt);
    try t.expectEqual(3, peer.n);
    try t.expect(peer.end and s.history.checkpoint == null);
    try t.expect(s.history.entries.items[s.leaf().?].memory == .omit);
    try t.expectEqual(msg.Role.user, s.history.lastRole().?);
}

test "an automatic memory checkpoint cannot crowd out an accepted follow-up or erase a good answer" {
    const summary: [8192]u8 = @splat('S');
    const Peer = struct {
        s: *Session = undefined,
        calls: usize = 0,
        room: usize,
        when: enum { early, late, mode_change, second },
        starts: usize = 0,
        ends: usize = 0,
        turns: usize = 0,
        failed: bool = false,
        fn observe(ctx: *anyopaque, e: events.Event) !void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (e.type == .turn_end and self.calls == 2) self.s.history.bytes = @import("limits.zig").max.history - self.room;
            if (e.type == .agent_start) self.starts += 1;
            if (e.type == .agent_end) self.ends += 1;
            if (e.type == .turn_start) self.turns += 1;
            if (self.calls == 2 and (if (self.when == .late) e.type == .compaction_start else e.type == .turn_end)) {
                try self.s.queue(.follow_up, prompt);
                if (self.when == .mode_change or self.when == .second) try self.s.queue(.follow_up, .{ .role = .user, .content = &.{.{ .text = &summary }} });
            }
            if (self.when == .mode_change or self.when == .second) {
                if (e.type == .compaction_end) {
                    try t.expect(e.result != null);
                    if (self.when == .mode_change) self.s.setQueueMode(.follow_up, true);
                }
                if (e.type == .agent_settled and self.calls >= 3) {
                    try t.expect(!e.aborted.?);
                    try t.expectEqualStrings("Queued input retained: HistoryLimitExceeded", e.errorMessage.?);
                    self.failed = true;
                }
            } else if (e.type == .compaction_end) {
                try t.expect(!e.willRetry.? and e.result == null);
                try t.expectEqualStrings("HistoryLimitExceeded", e.errorMessage.?);
                self.failed = true;
            }
        }
        fn send(ctx: *anyopaque, _: Request, d: *chat.Decoder) !?msg.Message {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.calls += 1;
            try d.feed(switch (self.calls) {
                2 => "data: {\"choices\":[{\"delta\":{\"content\":\"good\"},\"finish_reason\":\"stop\"}],\"usage\":{\"total_tokens\":8000}}\n\n",
                3 => "data: {\"choices\":[{\"delta\":{\"content\":\"" ++ &summary ++ "\"},\"finish_reason\":\"stop\"}]}\n\n",
                else => text_response,
            });
            return null;
        }
    };
    const room = try msg.Entry.ownedSize(t.allocator, .{ .role = .compactionSummary, .summary = &summary, .details = .{ .bytes = "{\"readFiles\":[],\"modifiedFiles\":[]}" } });
    for (std.enums.values(@FieldType(Peer, "when"))) |when| {
        const committed = when == .mode_change or when == .second;
        var peer: Peer = .{ .room = room + @as(usize, if (committed) 6144 else 0), .when = when };
        var s: Session = .{ .gpa = t.allocator, .cwd = "/", .model = .{ .id = "m" }, .system = "s", .compaction = .{ .enabled = true, .contextWindow = 8192, .reserveTokens = 1024, .keepRecentTokens = 2 }, .provider = .{ .ctx = &peer, .send = Peer.send } };
        defer s.deinit();
        peer.s = &s;
        const listeners = [_]events.Listener{.{ .ctx = &peer, .notify = Peer.observe }};
        try s.bind(.{ .listeners = &listeners });
        _ = try s.prompt(prompt);
        const answer = try s.prompt(prompt);
        try t.expectEqualStrings(if (when == .second) "ok" else "good", answer.content[0].text);
        try t.expect(peer.failed and (s.history.checkpoint != null) == committed);
        try t.expectEqual(@as(usize, if (when == .mode_change) 2 else 1), s.pendingCount());
        const turns: usize = if (when == .second) 3 else 2;
        try t.expectEqual(turns, peer.turns);
        try t.expectEqual(turns, peer.starts);
        try t.expectEqual(turns, peer.ends);
        try t.expectEqual(turns + 1, peer.calls);
    }
}

test "known result budget exhaustion stops before assistant commit and dispatch" {
    var h: Harness = .{ .mode = .bad, .input = read_response };
    var s = h.make(t.allocator);
    defer s.deinit();
    s.history.bytes = @import("limits.zig").max.history - 16 * 1024;
    try s.bind(.{ .listeners = &.{.{ .ctx = &h, .notify = Harness.onEvent }} });
    try t.expectError(error.ToolResultsExceedHistoryBudget, s.prompt(prompt));
    try t.expectEqual(1, h.calls);
    try t.expectEqual(0, h.results);
    try t.expectEqual(0, h.assistant_ends);
    try t.expectEqual(.user, s.history.entries.items[s.history.entries.items.len - 1].message.role);
}

test "a direct receipt is authoritative after a start event or cancellation in send" {
    const Peer = struct {
        start: bool,
        abort: bool,
        session: *Session = undefined,
        fn send(ptr: *anyopaque, _: Request, decoder: *chat.Decoder) !?msg.Message {
            const peer: *@This() = @ptrCast(@alignCast(ptr));
            if (peer.start) try decoder.start();
            decoder.request_sent = true;
            if (peer.abort) peer.session.abort();
            return .{ .role = .assistant, .stopReason = .stop, .content = &.{.{ .text = "final" }}, .usage = .{ .input = 3, .output = 4, .cost = .{ .total = 1 } } };
        }
    };
    for ([_]bool{ true, false }) |start| for ([_]bool{ false, true }) |abort| {
        var peer = Peer{ .start = start, .abort = abort };
        var rows: [2]trace.Record = undefined;
        var memory = trace.Memory.init(&rows, &.{});
        defer memory.deinit();
        var s = Session{ .gpa = t.allocator, .system = "", .cwd = "/", .model = .{ .id = "m" }, .trace = memory.context(), .provider = .{ .ctx = &peer, .send = Peer.send } };
        peer.session = &s;
        defer s.deinit();
        const result = try s.prompt(prompt);
        try t.expectEqual(if (abort) msg.Stop.aborted else .stop, result.stopReason.?);
        var out: [2]trace.Record = undefined;
        const span = (try memory.snapshot(&out, &.{})).spans[1];
        try t.expectEqual(if (abort) trace.Status.aborted else .stop, span.status.?);
        try t.expectEqual(start, span.firstMs != null);
        try t.expect(span.meter != null);
        try t.expect(!span.uncertain);
        try t.expectEqual(7, span.meter.?.total);
        try t.expectEqual(1, span.meter.?.cost.?);
    };
}

test "only a successfully accepted compatibility DONE can settle a request with no finish reason" {
    const Peer = struct {
        mode: enum { done, eof, short, strict },
        fn send(ctx: *anyopaque, _: Request, d: *chat.Decoder) !?msg.Message {
            const peer: *@This() = @ptrCast(@alignCast(ctx));
            d.request_sent = true;
            try d.feed("data: {\"choices\":[{\"delta\":{\"content\":\"ok\"}}],\"usage\":{\"total_tokens\":7,\"cost\":1,\"is_byok\":false}}\n\n");
            if (peer.mode != .eof) try d.feed("data: [DONE]\n\n");
            if (peer.mode == .short) return error.HttpTransport;
            return null;
        }
    };
    for (std.enums.values(@FieldType(Peer, "mode"))) |mode| {
        var peer = Peer{ .mode = mode };
        var spans: [2]trace.Record = undefined;
        var recorder = trace.Memory.init(&spans, &.{});
        defer recorder.deinit();
        var s = Session{ .gpa = t.allocator, .system = "", .cwd = "/", .model = .{ .id = "m", .provider = "local", .require_finish = mode == .strict }, .trace = recorder.context(), .provider = .{ .ctx = &peer, .send = Peer.send } };
        defer s.deinit();
        const result = try s.prompt(prompt);
        var copy: [2]trace.Record = undefined;
        const span = (try recorder.snapshot(&copy, &.{})).spans[1];
        try t.expectEqual(mode == .done, result.stopReason == .stop);
        try t.expectEqual(mode != .done, s.request_uncertain);
        try t.expectEqual(s.request_uncertain, span.uncertain);
        try t.expectEqual(7, span.meter.?.total);
        try t.expectEqual(mode == .done, span.meter.?.cost != null);
    }
}

test "cancelling at text_end abandons the answer, not the observed POST outcome" {
    const Stub = struct {
        fn send(_: *anyopaque, _: Request, decoder: *chat.Decoder) !?msg.Message {
            decoder.request_sent = true;
            try decoder.feed(text_response);
            return null;
        }
        fn notify(ctx: *anyopaque, e: events.Event) !void {
            if (e.assistantMessageEvent) |update| if (update.type == .text_end) {
                const session: *Session = @ptrCast(@alignCast(ctx));
                session.abort();
            };
        }
    };
    var unused: u8 = 0;
    var s = Session{ .gpa = t.allocator, .cwd = "/", .system = "", .model = .{ .id = "m" }, .provider = .{ .ctx = &unused, .send = Stub.send } };
    defer s.deinit();
    try s.bind(.{ .listeners = &.{.{ .ctx = &s, .notify = Stub.notify }} });
    const result = try s.prompt(prompt);
    try t.expectEqual(.aborted, result.stopReason.?);
    try t.expect(!s.request_uncertain and result.requestOutcomeUnknown == null);
}

test "failed history admission does not erase an uncertain transport outcome" {
    const Dropped = struct {
        fn send(_: *anyopaque, _: Request, d: *chat.Decoder) !?msg.Message {
            d.request_sent = true;
            const bytes: [16384]u8 = @splat('x');
            try d.feed(try d.arena.print("data: {{\"choices\":[{{\"delta\":{{\"content\":\"{s}\"}}}}]}}\n\n", .{&bytes}));
            return error.HttpTransport;
        }
    };
    var h: Harness = .{};
    var s = h.make(t.allocator);
    defer s.deinit();
    s.provider.send = Dropped.send;
    s.history.bytes = @import("limits.zig").max.history - 8192;
    try t.expectError(error.HistoryLimitExceeded, s.prompt(prompt));
    try t.expect(s.request_uncertain);
}

test "a closed session log cannot advance memory or issue the next model call" {
    var h: Harness = .{};
    var journal = try @import("store/journal.zig").Journal.init(t.allocator, .{ .name = "" }, "/", null);
    defer journal.deinit();
    var s = h.make(t.allocator);
    defer s.deinit();
    s.journal = &journal;
    try s.appendStartup(&.{.{ .text = "initial" }});
    const used = s.history.bytes;
    try journal.finish();
    s.request_uncertain = true; // A previous prompt's POST must not taint this failed admission.
    try t.expectError(error.SessionClosed, s.prompt(prompt));
    try t.expect(!s.request_uncertain);
    try t.expectEqual(1, s.history.entries.items.len);
    try t.expectEqual(used, s.history.bytes);
    try t.expectEqual(0, h.calls);
}

test "error before/after start, explicit result and abort have one assistant and closed lifecycle" {
    var h: Harness = .{};
    for ([_]@TypeOf(h.mode){ .ok, .fail, .fail_late, .abort, .direct }) |mode| for (0..3) |capacity| {
        h = .{ .mode = mode };
        var spans: [2]trace.Record = undefined;
        var blocks: [1]trace.Block = undefined;
        var memory = trace.Memory.init(spans[0..capacity], &blocks);
        defer memory.deinit();
        var s = h.make(t.allocator);
        if (capacity > 0) s.trace = memory.context();
        defer s.deinit();
        try s.bind(.{ .listeners = &.{.{ .ctx = &h, .notify = Harness.onEvent }} });
        const last = try s.prompt(prompt);
        try t.expectEqualStrings("medium", last.thinkingLevel.?);
        const expected: msg.Stop = switch (mode) {
            .fail, .fail_late => .@"error",
            .abort => .aborted,
            else => .stop,
        };
        try t.expectEqual(expected, last.stopReason.?);
        for ([_]usize{ h.assistant_starts, h.assistant_ends, h.ends, h.settlements, h.turns }) |v| try t.expectEqual(1, v);
        try t.expectEqual(3, s.history.count());
        try t.expect(!s.busy());
        try t.expectEqual(1, h.calls);
        if (mode == .ok or mode == .direct) try t.expectEqualStrings(if (mode == .ok) "ok" else "final", last.content[0].text);
        if (expected == .@"error") try t.expectEqualStrings("ProviderFailed", last.errorMessage.?);
        var out: [2]trace.Record = undefined;
        var parts: [1]trace.Block = undefined;
        const snap = try memory.snapshot(&out, &parts);
        try t.expectEqual(capacity, snap.spans.len);
        try t.expectEqual(@intFromBool(capacity == 1), snap.dropped);
        for (snap.spans) |row| try t.expectEqualStrings(@tagName(expected), @tagName(row.status.?));
        if (capacity == 2) try t.expectEqual(mode == .ok or mode == .fail_late, snap.spans[1].firstMs != null);
    };
}

test "setup failure throws unchanged and credential failure yields only one assistant without a send" {
    const Failure = struct {
        fn setup(p: *anyopaque, _: chat.Model, _: *const os.Cancel) !void {
            Harness.get(p).auth += 1;
            return error.Unavailable;
        }
        fn credential(p: *anyopaque, _: chat.Model, _: *const os.Cancel) !?@import("providers/request.zig").Grant {
            Harness.get(p).auth += 1;
            return error.Unavailable;
        }
    };
    for ([_]bool{ false, true }) |observe| for ([_]bool{ false, true }) |setup| {
        var h: Harness = .{};
        var spans: [2]trace.Record = undefined;
        var memory = trace.Memory.init(&spans, &.{});
        defer memory.deinit();
        var s = h.make(t.allocator);
        defer s.deinit();
        if (observe) s.trace = memory.context();
        try s.bind(.{ .listeners = &.{.{ .ctx = &h, .notify = Harness.onEvent }} });
        if (setup) {
            s.provider.check = Failure.setup;
            try t.expectError(error.Unavailable, s.prompt(prompt));
            try t.expectEqual(0, s.history.entries.items.len);
        } else {
            s.provider.credential = Failure.credential;
            const last = try s.prompt(prompt);
            try t.expectEqual(.@"error", last.stopReason.?);
            try t.expectEqualStrings("Unavailable", last.errorMessage.?);
        }
        try t.expectEqual(1, h.auth);
        try t.expectEqual(0, h.calls);
        try t.expectEqual(@intFromBool(!setup), h.assistant_ends);
        try t.expect(!s.busy());
        var out: [2]trace.Record = undefined;
        const snap = try memory.snapshot(&out, &.{});
        try t.expectEqual(if (observe) @as(usize, 2) else 0, snap.spans.len);
        if (observe) {
            try t.expectEqual(if (setup) trace.Kind.setup else .request, snap.spans[1].kind);
            for (snap.spans) |row| try t.expect(row.status == .@"error" and row.meter == null and row.firstMs == null);
        }
    };
}

test "continuation uses the visible tail even if an omitted failure is still owned" {
    const Stub = struct {
        fn send(_: *anyopaque, request: Request, d: *chat.Decoder) !?msg.Message {
            try t.expect(std.mem.find(u8, request.body, "hidden") == null);
            try d.feed(text_response);
            return null;
        }
    };
    var ctx: u8 = 0;
    var s: Session = .{ .gpa = t.allocator, .cwd = "/", .system = "s", .model = .{ .id = "m" }, .provider = .{ .ctx = &ctx, .send = Stub.send } };
    defer s.deinit();
    _ = try s.history.append(t.allocator, prompt);
    _ = try s.history.append(t.allocator, .{ .role = .assistant, .stopReason = .@"error", .errorMessage = "hidden" });
    try t.expectError(error.NoInput, s.continueRun());
    s.history.hide(1);
    const reply = try s.continueRun();
    try t.expectEqualStrings("ok", reply.content[0].text);
    try t.expectError(error.NoInput, s.continueRun());
}

test "workers share one recorder but keep explicit parents when requests resume in reverse" {
    const Peer = struct {
        gate: rt.Gate = .{},
        started: bool = false,
        released: bool = false,
        failure: ?anyerror = null,
        fn send(ctx: *anyopaque, request: Request, decoder: *chat.Decoder) !?msg.Message {
            const peer: *@This() = @ptrCast(@alignCast(ctx));
            try decoder.start();
            peer.gate.lock();
            defer peer.gate.unlock();
            peer.started = true;
            peer.gate.wake();
            while (!peer.released) peer.gate.wait();
            try request.cancel.check();
            try decoder.feed(text_response);
            return null;
        }
        fn done(ctx: *anyopaque, err: ?anyerror) void {
            const peer: *@This() = @ptrCast(@alignCast(ctx));
            peer.gate.lock();
            defer peer.gate.unlock();
            peer.failure = err;
            peer.gate.wake();
        }
        fn start(peer: *@This(), s: *Session) !std.Thread {
            const thread = try s.startWorker(prompt, peer, done);
            peer.gate.lock();
            defer peer.gate.unlock();
            while (!peer.started and peer.failure == null) peer.gate.wait();
            return thread;
        }
        fn release(peer: *@This(), thread: std.Thread) void {
            peer.gate.lock();
            peer.released = true;
            peer.gate.wake();
            peer.gate.unlock();
            thread.join();
        }
    };
    var spans: [6]trace.Record = undefined;
    var blocks: [1]trace.Block = undefined;
    var memory = trace.Memory.init(&spans, &blocks);
    defer memory.deinit();
    var a: Peer = .{};
    var b: Peer = .{};
    defer a.gate.deinit();
    defer b.gate.deinit();
    var first = Session{ .gpa = t.allocator, .cwd = "/", .system = "", .model = .{ .id = "first" }, .trace = memory.context().start(.tool), .provider = .{ .ctx = &a, .send = Peer.send } };
    defer first.deinit();
    var second = Session{ .gpa = t.allocator, .cwd = "/", .system = "", .model = .{ .id = "second" }, .trace = memory.context().start(.tool), .provider = .{ .ctx = &b, .send = Peer.send } };
    defer second.deinit();
    var rows: [6]trace.Record = undefined;
    var parts: [1]trace.Block = undefined;
    {
        const task = try a.start(&first);
        defer a.release(task);
        {
            const other = try b.start(&second);
            defer b.release(other);
            const live = try memory.snapshot(&rows, &parts);
            try t.expectEqual(6, live.spans.len);
            for (live.spans) |row| try t.expect(row.status == null);
        }
        first.abort();
    }
    try t.expect(a.failure == null and b.failure == null);
    first.trace.end(.ok);
    second.trace.end(.ok);
    const snap = try memory.snapshot(&rows, &parts);
    try t.expectEqual(0, snap.dropped);
    for (snap.spans, [_]usize{ 0, 0, 1, 3, 2, 5 }, [_]trace.Status{ .ok, .ok, .aborted, .aborted, .stop, .stop }) |row, parent, status| {
        try t.expectEqual(parent, row.parent);
        try t.expectEqual(status, row.status.?);
    }
    try t.expectEqual(6, snap.blocks[0].span);
}

test "a late abort from an agent_settled listener does not change the published run status" {
    const Listener = struct {
        fn notify(p: *anyopaque, e: events.Event) !void {
            if (e.type == .agent_settled) {
                try t.expect(e.aborted == false);
                const s: *Session = @ptrCast(@alignCast(p));
                s.abort();
            }
        }
    };
    var h: Harness = .{};
    var rows: [2]trace.Record = undefined;
    var blocks: [1]trace.Block = undefined;
    var recorder = trace.Memory.init(&rows, &blocks);
    defer recorder.deinit();
    var s = h.make(t.allocator);
    defer s.deinit();
    s.trace = recorder.context();
    try s.bind(.{ .listeners = &.{.{ .ctx = &s, .notify = Listener.notify }} });
    try t.expectEqual(.stop, (try s.prompt(prompt)).stopReason.?);
    try t.expect(s.cancel.stopped());
    var copy: [2]trace.Record = undefined;
    var parts: [1]trace.Block = undefined;
    const snap = try recorder.snapshot(&copy, &parts);
    try t.expectEqual(.stop, snap.spans[0].status.?);
    try t.expectEqual(.stop, snap.spans[1].status.?);
}

test "session stays busy until all agent_end listeners return" {
    const Task = struct {
        fn run(s: *Session, h: *Harness) void {
            _ = s.prompt(prompt) catch unreachable;
            h.gate.lock();
            h.returned = true;
            h.gate.unlock();
        }
        fn wait(s: *Session, h: *Harness) void {
            s.waitForIdle();
            h.gate.lock();
            h.wait_returned = true;
            h.gate.unlock();
        }
    };
    var h: Harness = .{ .mode = .block_end };
    defer h.gate.deinit();
    var s = h.make(t.allocator);
    defer s.deinit();
    try s.bind(.{ .listeners = &.{.{ .ctx = &h, .notify = Harness.onEvent }} });
    const task = try std.Thread.spawn(.{}, Task.run, .{ &s, &h });
    h.gate.lock();
    while (!h.blocked) h.gate.wait();
    h.gate.unlock();
    const waiter = try std.Thread.spawn(.{}, Task.wait, .{ &s, &h });
    try t.expectError(error.Busy, s.reset());
    try t.expectError(error.Busy, s.continueRun());
    try t.expectError(error.Busy, s.prompt(prompt));
    h.gate.lock();
    try t.expect(!h.returned and !h.wait_returned and h.settlements == 0);
    h.release = true;
    h.gate.wake();
    h.gate.unlock();
    task.join();
    waiter.join();
    try t.expect(h.returned and h.wait_returned and !s.busy());
    h.mode = .ok;
    _ = try s.prompt(prompt);
    try t.expectEqual(2, h.ends);
    try s.reset();
    try t.expectEqual(2, s.generation);
}

test "continue consumes one steer before follow-up; end leaves the remainder intact" {
    var h: Harness = .{ .stop = true };
    var s = h.make(t.allocator);
    defer s.deinit();
    try t.expectError(error.NoContext, s.continueRun());
    _ = try s.history.append(t.allocator, .{ .role = .system });
    try t.expectError(error.NoContext, s.continueRun());
    _ = try s.prompt(prompt);
    try t.expectError(error.NoInput, s.continueRun());
    var pool = std.heap.ArenaAllocator.init(t.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    for ([_]Bytes{ "A", "B", "C" }, 0..) |text, i| try s.queue(if (i == 2) .follow_up else .steer, try msg.Message.text(a, .user, text));
    for ([_]Bytes{ "A", "B", "C" }) |expected| {
        const count = s.history.entries.items.len;
        try t.expectEqualStrings(expected, (try s.peek(a))[0].content[0].text);
        _ = try s.continueRun();
        try t.expectEqual(count + 2, s.history.entries.items.len);
        try t.expectEqualStrings(expected, s.history.entries.items[count].message.content[0].text);
    }
    try t.expectEqual(0, (try s.peek(a)).len);
    for ([_]msg.Role{ .user, .toolResult }) |role| {
        _ = try s.history.append(t.allocator, .{ .role = role, .toolCallId = "prior", .content = &.{.{ .text = "context" }} });
        const count = s.history.entries.items.len;
        _ = try s.continueRun();
        try t.expectEqual(count + 1, s.history.entries.items.len);
    }
}

test "new steering during next-turn preparation; queued messages own their images" {
    const plus = struct {
        fn prepare(_: ?*anyopaque, s: *Session) !void {
            if (s.history.count() == 3) try s.queue(.steer, prompt);
        }
    };
    var h: Harness = .{};
    var s = h.make(t.allocator);
    defer s.deinit();
    s.hooks.prepareNext = plus.prepare;
    s.follow_up.mode = .all;
    var data = [_]u8{'X'};
    for (0..2) |i| {
        data[0] = if (i == 0) 'A' else 'B';
        try s.queue(.follow_up, .{ .role = .user, .content = &.{ .{ .text = "same" }, .{ .image = .{ .mimeType = "image/png", .data = &data } } } });
    }
    _ = try s.prompt(prompt);
    try t.expectEqual(3, h.calls);
    const messages = try s.history.snapshot(t.allocator);
    defer t.allocator.free(messages);
    for ([_]u8{ 'A', 'B' }, 0..) |ch, i| try t.expectEqual(ch, messages[5 + i].message.content[1].image.data[0]);
}

test "a literal replacing a virtual selection must pass preflight before claiming steer" {
    const routing = @import("models/virtual.zig");
    const Peer = struct {
        fn route(_: *anyopaque, _: Allocator, _: routing.Query) !routing.Decision {
            return .{ .id = "permitted", .thinking = .off };
        }
        fn check(ctx: *anyopaque, model: chat.Model, _: *const os.Cancel) !void {
            Harness.get(ctx).auth += 1;
            if (!std.mem.eql(u8, model.id, "permitted")) return error.NotAvailable;
        }
        fn prepare(_: ?*anyopaque, s: *Session) !void {
            s.model = .{ .id = "denied" };
            try s.queue(.steer, prompt);
        }
        fn send(ctx: *anyopaque, _: Request, d: *chat.Decoder) !?msg.Message {
            const h = Harness.get(ctx);
            h.calls += 1;
            try d.feed(if (h.calls == 1) read_response else text_response);
            return null;
        }
    };
    var h: Harness = .{};
    const router: routing.Router = .{ .ctx = &h, .id = "auto", .targets = &.{.{ .id = "permitted", .contextWindow = 50000 }}, .route = Peer.route };
    var s = h.make(t.allocator);
    defer s.deinit();
    s.model = .{ .id = "auto", .virtual = true };
    s.router = &router;
    s.hooks.prepareNext = Peer.prepare;
    s.provider = .{ .ctx = &h, .check = Peer.check, .send = Peer.send };
    try t.expectError(error.NotAvailable, s.prompt(prompt));
    try t.expect(h.auth == 2 and h.calls == 1 and s.pendingCount() == 1);
    try t.expectEqual(.toolResult, s.history.lastRole().?);
}

test "a tool continuation binds the thinking level selected by prepareNext" {
    const Peer = struct {
        fn prepare(_: ?*anyopaque, s: *Session) !void {
            s.model.thinking = "high";
        }
        fn send(ctx: *anyopaque, req: Request, d: *chat.Decoder) !?msg.Message {
            const h = Harness.get(ctx);
            h.calls += 1;
            const level = try wire.str(try wire.parse(d.arena, req.body), "reasoning_effort");
            if (h.calls == 1) {
                try t.expect(level == null);
                try d.feed(read_response);
            } else {
                h.stop = std.mem.eql(u8, level orelse "", "high");
                try d.feed(text_response);
            }
            return null;
        }
    };
    var h: Harness = .{};
    var s = h.make(t.allocator);
    defer s.deinit();
    s.model.thinking = "off";
    s.hooks.prepareNext = Peer.prepare;
    s.provider.send = Peer.send;
    const answer = try s.prompt(prompt);
    try t.expect(h.calls == 2 and h.stop);
    try t.expectEqualStrings("high", answer.thinkingLevel.?);
    try t.expectEqualStrings("high", s.history.entries.items[s.history.selection.?].message.thinkingLevel.?);
}

test "revocation in prepareNext or an earlier worker group stops later writes" {
    const Revoke = struct {
        const later =
            \\data: {"choices":[{"delta":{"tool_calls":[{"index":0,"id":"late","function":{"name":"write","arguments":"{\"path\":\"late\",\"content\":\"bad\"}"}}]},"finish_reason":"tool_calls"}]}
        ;
        fn beforeTurn(ctx: ?*anyopaque, s: *Session) !void {
            s.writes = null;
            const h = Harness.get(ctx);
            h.input = later;
            h.stop = true;
        }
        fn afterGroup(ctx: ?*anyopaque, _: tools.Invocation, _: rt.Result) !tools.Patch {
            const s: *Session = @ptrCast(@alignCast(ctx.?));
            s.writes = null;
            return .{};
        }
        fn noop(_: tools.Context, _: std.json.Value) !rt.Result {
            return .{ .text = "ok" };
        }
    };
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try tmp.dir.realPathFileAlloc(t.io, ".", t.allocator);
    defer t.allocator.free(cwd);
    var scope: tools.WriteScope = .{ .root = .{ .cwd = cwd, .fd = tmp.dir.handle }, .allowed = .initOne(.write) };
    defer scope.queue.gate.deinit();
    const one =
        \\data: {"choices":[{"delta":{"tool_calls":[{"index":0,"id":"a","function":{"name":"noop","arguments":"{}"}}]},"finish_reason":"tool_calls"}]}
    ;
    const five =
        \\data: {"choices":[{"delta":{"tool_calls":[{"index":0,"id":"a","function":{"name":"noop","arguments":"{}"}},{"index":1,"id":"b","function":{"name":"noop","arguments":"{}"}},{"index":2,"id":"c","function":{"name":"noop","arguments":"{}"}},{"index":3,"id":"d","function":{"name":"noop","arguments":"{}"}},{"index":4,"id":"late","function":{"name":"write","arguments":"{\"path\":\"late\",\"content\":\"bad\"}"}}]},"finish_reason":"tool_calls"}]}
    ;
    for ([_]bool{ false, true }) |between_turns| {
        var h: Harness = .{ .mode = .bad, .input = if (between_turns) one else five, .stop = !between_turns };
        var s = h.make(t.allocator);
        defer s.deinit();
        s.cwd = cwd;
        s.writes = &scope;
        s.registry = &.{ tools.write, .{ .declaration = .{ .name = "noop", .description = "ok", .parameters = .{ .bytes = "{\"type\":\"object\"}" } }, .execute = Revoke.noop } };
        if (between_turns) s.hooks.prepareNext = Revoke.beforeTurn else s.tool_hooks = .{ .ctx = &s, .after = Revoke.afterGroup };
        _ = try s.prompt(prompt);
        const last = s.history.entries.getLast().message;
        try t.expectEqualStrings("late", last.toolCallId.?);
        try t.expect(last.isError.?);
        try t.expectEqualStrings("WriteNotAuthorized", last.content[0].text);
        try t.expectError(error.FileNotFound, tmp.dir.statFile(t.io, "late", .{}));
        if (between_turns) {
            var active = try msg.replay(t.allocator, s.history.entries.items);
            defer active.deinit(t.allocator);
            try t.expectEqual(1, active.items.len);
            try t.expectEqualStrings("noop", active.items[0].name);
        }
    }
}

fn twoTurn(a: Allocator) !void {
    const Trace = struct {
        fn encode(ptr: *anyopaque, event: events.Event) !void {
            const allocator: *const Allocator = @ptrCast(@alignCast(ptr));
            const json = try wire.encode(allocator.*, event);
            defer allocator.free(json);
            try t.expect(std.mem.find(u8, json, "fixture-token-") == null);
        }
    };
    var pool = std.heap.ArenaAllocator.init(a);
    defer pool.deinit();
    const arena = pool.allocator();
    const opts = try cli.parse(arena, &.{ "--no-session", "-p", "@.zigversion", "inspect" });
    var cwd: [std.posix.PATH_MAX]u8 = undefined;
    const files = try attachments.collect(arena, try os.cwd(&cwd), opts.files.items);
    const question = try cli.initial(arena, "", files.text, opts.messages.items);
    var h: Harness = .{ .mode = .read };
    var s = h.make(a);
    defer s.deinit();
    var observer_allocator = a;
    try s.bind(.{ .listeners = &.{ .{ .ctx = &h, .notify = Harness.onEvent }, .{ .ctx = &observer_allocator, .notify = Trace.encode } } });
    const response = try s.prompt(try msg.Message.text(arena, .custom, question));
    try t.expectEqual(.stop, response.stopReason.?);
    try t.expectEqualStrings("ok", response.content[0].text);
    try t.expectEqual(2, h.auth);
    try t.expectEqual(2, h.calls);
    try t.expectEqual(1, h.results);
    const messages = try s.history.visible(arena);
    try t.expectEqual(false, messages[3].message.isError.?);
    try t.expectEqual(.custom, messages[1].message.role);
}

test "each allocation may fail along the entire two-turn path, including tool reads and promotion" {
    try std.testing.checkAllAllocationFailures(t.allocator, twoTurn, .{});
}

test "invalid UTF-8, duplicate ID, malformed second call and length reject the entire batch" {
    const probe = struct {
        fn fail(_: tools.Context, _: std.json.Value) !rt.Result {
            @panic("truncated batch executed a tool");
        }
    };
    var h: Harness = .{ .mode = .bad };
    var s = h.make(t.allocator);
    defer s.deinit();
    s.registry = &.{.{ .declaration = .{ .name = "probe", .description = "probe", .parameters = .{ .bytes = "{\"type\":\"object\"}" } }, .execute = probe.fail }};
    const stop = "data: {\"choices\":[{\"finish_reason\":\"tool_calls\"}]}";
    const duplicate = "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":1,\"id\":\"one\",\"function\":{}}]}}]}";
    const length = "data: {\"choices\":[{\"finish_reason\":\"length\"}]}";
    for ([_]Bytes{ first_batch ++ stop, first_batch ++ duplicate, first_batch ++ "data: \xff", first_batch, first_batch ++ length }, 0..) |input, i| {
        try s.reset();
        h.input = input;
        const last = try s.prompt(prompt);
        try t.expectEqual(@as(msg.Stop, if (i == 4) .length else .@"error"), last.stopReason.?);
    }
}
