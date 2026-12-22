const std = @import("std");
const t = std.testing;
const os = @import("../platform.zig");
const msg = @import("../protocol/message.zig");
const request = @import("../providers/request.zig");
const chat = @import("../providers/chat.zig");
const routing = @import("virtual.zig");
const Session = @import("../session.zig").Session;
const prompt: msg.Message = .{ .role = .user, .content = &.{.{ .text = "question" }} };

const Fake = struct {
    routes: usize = 0,
    checks: usize = 0,
    keys: usize = 0,
    sent: usize = 0,
    deny: bool = false,
    expect_reason: routing.Reason = .user,
    limit: ?u64 = null,
    journal: ?*Journal = null,
    events: usize = 0,

    fn get(ctx: *anyopaque) *Fake {
        return @ptrCast(@alignCast(ctx));
    }
    fn pick(ctx: *anyopaque, _: std.mem.Allocator, q: routing.Query) !routing.Decision {
        get(ctx).routes += 1;
        try t.expect(q.selected.virtual and q.reason == get(ctx).expect_reason);
        return .{ .id = "child", .thinking = .max, .state = .{ .bytes = "{\"version\":1}" } };
    }
    fn physical(model: chat.Model) !void {
        try t.expect(!model.virtual and model.images == .blocked);
        try t.expectEqualStrings("child", model.id);
        try t.expectEqualStrings("low", model.thinking);
    }
    fn check(ctx: *anyopaque, model: chat.Model, _: *const os.Cancel) !void {
        try physical(model);
        const self = get(ctx);
        self.checks += 1;
        if (self.deny) return error.NotAvailable;
    }
    fn key(ctx: *anyopaque, model: chat.Model, _: *const os.Cancel) !?request.Grant {
        try physical(model);
        get(ctx).keys += 1;
        return null;
    }
    fn send(ctx: *anyopaque, r: request.Request, d: *chat.Decoder) !?msg.Message {
        try physical(d.model);
        const self = get(ctx);
        self.sent += 1;
        if (self.journal) |j| try t.expect(j.file == null);
        const wire = @import("../protocol/wire.zig");
        self.limit = try wire.number(try wire.parse(d.arena, r.body), "max_tokens");
        try t.expect(std.mem.find(u8, r.body, "\"model\":\"child\"") != null);
        try t.expect(std.mem.find(u8, r.body, "version") == null);
        return .{ .role = .assistant, .model = "service-alias", .stopReason = .stop };
    }
    fn observe(ctx: *anyopaque, event: @import("../protocol/events.zig").Event) !void {
        if (event.type != .entry_appended) return;
        const self = get(ctx);
        try t.expect(self.journal.?.file != null);
        self.events += 1;
    }
};

const Journal = @import("../store/journal.zig").Journal;

test "a host cannot restore a virtual name into an ordinary physical dispatch or summary" {
    const temp = @import("../store/fixture.zig");
    const dir = try temp.directory();
    defer temp.cleanup(dir);
    var j = try Journal.init(t.allocator, .{ .name = dir }, "/", "alias");
    defer j.deinit();
    var history: msg.History = .{};
    defer history.deinit(t.allocator);
    _ = try history.append(t.allocator, prompt);
    try j.record(history.entries.items, .{ .id = "auto", .virtual = true }, null);
    try j.finish();
    var reopened = try Journal.init(t.allocator, .{ .name = dir }, "/", null);
    defer reopened.deinit();
    const Host = struct {
        fn send(p: *anyopaque, _: request.Request, _: *chat.Decoder) !?msg.Message {
            const sent: *bool = @ptrCast(p);
            sent.* = true;
            return .{ .role = .assistant, .stopReason = .stop };
        }
    };
    var sent = false;
    var s: Session = .{ .gpa = t.allocator, .cwd = "/", .system = "test", .registry = &.{}, .journal = &reopened, .model = .{ .id = "" }, .provider = .{ .ctx = &sent, .send = Host.send } };
    defer s.deinit();
    const saved = try reopened.restore("alias", &s.history);
    s.model.id = try saved.resumeModel("local", "");
    const leaf = reopened.index.leaf();
    const summary = routing.choose(&s, t.allocator, true, null);
    try t.expectError(error.VirtualModelUnavailable, s.prompt(prompt));
    try t.expectError(error.VirtualModelUnavailable, summary);
    try t.expect(!sent and leaf == reopened.index.leaf());
}

test "a journal preview owns space to install the selected route without a session wrapper" {
    const temp = @import("../store/fixture.zig");
    const dir = try temp.directory();
    defer temp.cleanup(dir);
    var j = try Journal.init(t.allocator, .{ .name = dir }, "/", "move");
    defer j.deinit();
    var h: msg.History = .{};
    defer h.deinit(t.allocator);
    _ = try h.append(t.allocator, prompt);
    try j.record(h.entries.items, .{ .id = "auto", .virtual = true }, null);
    const id = j.index.nodes.items[0].id;
    _ = try h.append(t.allocator, prompt);
    try j.record(h.entries.items, .{ .id = "other" }, null);
    {
        var pool = std.heap.ArenaAllocator.init(t.allocator);
        defer pool.deinit();
        var move: Journal.Move = .{};
        defer move.history.deinit(t.allocator);
        try j.preview(pool.allocator(), id, &move, .{ .id = "other" }, true, &.{});
        try t.expect(j.route_buffer != null);
        try j.applyMove(&move, id, "selected", &h);
    }
    try t.expect(j.saved.virtual);
    try t.expectEqualStrings("auto", j.saved.model.?);
}

test "installing a virtual memory history never turns its selected ID into a literal request" {
    var peer = Fake{};
    const router: routing.Router = .{ .ctx = &peer, .id = "auto", .targets = &.{.{ .id = "child", .contextWindow = 2000, .maxThinking = .low, .images = false }}, .route = Fake.pick };
    var source: Session = .{ .gpa = t.allocator, .cwd = "/", .system = "instructions", .registry = &.{}, .router = &router, .model = .{ .id = "auto", .virtual = true }, .provider = .{ .ctx = &peer, .send = Fake.send } };
    defer source.deinit();
    _ = try source.prompt(prompt);
    const Host = struct {
        fn send(p: *anyopaque, _: request.Request, _: *chat.Decoder) !?msg.Message {
            const sent: *bool = @ptrCast(p);
            sent.* = true;
            return .{ .role = .assistant, .stopReason = .stop };
        }
    };
    var sent = false;
    var target: Session = .{ .gpa = t.allocator, .cwd = "/", .system = "test", .registry = &.{}, .model = .{ .id = "auto" }, .provider = .{ .ctx = &sent, .send = Host.send } };
    defer target.deinit();
    try target.install(&source.history, null);
    const leaf = target.leaf();
    try t.expectError(error.VirtualModelUnavailable, target.prompt(prompt));
    try t.expectError(error.VirtualModelUnavailable, target.appendStartup(&.{.{ .text = "note" }}));
    try t.expectError(error.VirtualModelUnavailable, routing.choose(&target, t.allocator, true, null));
    try t.expect(!sent and leaf == target.leaf());
}

test "a later local answer does not clear remote history when handed to a virtual host" {
    var peer = Fake{};
    const router: routing.Router = .{ .ctx = &peer, .id = "auto", .targets = &.{.{ .id = "child", .contextWindow = 2000, .maxThinking = .low, .images = false }}, .route = Fake.pick };
    var s: Session = .{ .gpa = t.allocator, .cwd = "/", .system = "instructions", .registry = &.{}, .router = &router, .model = .{ .id = "auto", .virtual = true }, .provider = .{ .ctx = &peer, .send = Fake.send } };
    defer s.deinit();
    var history: msg.History = .{};
    defer history.deinit(t.allocator);
    for ([_][]const u8{ "openai", "local" }) |provider| _ = try history.append(t.allocator, .{ .role = .assistant, .provider = provider, .model = "other", .api = "openai-completions", .stopReason = .stop });
    try s.install(&history, null);
    const leaf = s.leaf();
    try t.expectError(error.ExplicitModelRequired, s.prompt(prompt));
    try t.expectError(error.ExplicitModelRequired, routing.choose(&s, t.allocator, true, null));
    try t.expect(peer.routes == 0 and peer.sent == 0 and s.leaf() == leaf);
}

test "a memory fork at the first input retains the literal selection before the assistant" {
    try checkFork(.{ .id = "remote", .provider = "openai" });
    try checkFork(.{ .id = "auto" });
}

fn checkFork(model: chat.Model) !void {
    const Literal = struct {
        fn send(_: *anyopaque, _: request.Request, d: *chat.Decoder) !?msg.Message {
            return .{ .role = .assistant, .model = d.model.id, .provider = d.model.provider, .api = "openai-completions", .stopReason = .stop };
        }
    };
    var peer = Fake{};
    var source: Session = .{ .gpa = t.allocator, .cwd = "/", .system = "instructions", .registry = &.{}, .model = model, .provider = .{ .ctx = &peer, .send = Literal.send } };
    defer source.deinit();
    _ = try source.prompt(prompt);
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const out = @import("../modes.zig").Output{ .mode = .rpc, .session = &source, .id = source.memory_id, .listeners = &.{} };
    const items = source.history.entries.items;
    const user = items[items.len - 2];
    try t.expectEqual(.user, user.message.role);
    const id = try user.memoryId(arena.allocator(), out.id, items.len - 1);
    var prefix: msg.History = .{};
    defer prefix.deinit(t.allocator);
    _ = try @import("../rpc_views.zig").memoryFork(arena.allocator(), &out, .{ .entryId = id, .position = .at }, &prefix);
    const router: routing.Router = .{ .ctx = &peer, .id = "auto", .targets = &.{.{ .id = "child", .contextWindow = 2000, .maxThinking = .low, .images = false }}, .route = Fake.pick };
    var target: Session = .{ .gpa = t.allocator, .cwd = "/", .system = "instructions", .registry = &.{}, .router = &router, .model = .{ .id = "auto", .virtual = true }, .provider = .{ .ctx = &peer, .send = Fake.send } };
    defer target.deinit();
    try target.install(&prefix, null);
    const leaf = target.leaf();
    try t.expectError(error.ExplicitModelRequired, target.continueRun());
    try t.expectError(error.ExplicitModelRequired, target.prompt(prompt));
    try t.expect(peer.routes == 0 and peer.sent == 0 and target.leaf() == leaf);
    target.explicit_route = .{ .provider = .local, .id = "auto" };
    if (std.mem.eql(u8, model.provider, "local")) {
        _ = try target.continueRun();
        try t.expect(peer.routes == 1 and peer.sent == 1);
    } else try t.expectError(error.ExplicitModelRequired, target.continueRun());
}

test "the routed checkpoint needs only the rebuilt system and physical answer after publication" {
    const Peer = struct {
        fn route(ctx: *anyopaque, _: std.mem.Allocator, q: routing.Query) !routing.Decision {
            const p = Fake.get(ctx);
            p.routes += 1;
            return .{ .id = if (p.routes == 1 or q.reason == .direct) "large" else "small", .thinking = .off };
        }
        fn send(ctx: *anyopaque, _: request.Request, d: *chat.Decoder) !?msg.Message {
            const p = Fake.get(ctx);
            p.sent += 1;
            const text = if (p.sent == 1) try d.arena.alloc(u8, 8000) else try d.arena.alloc(u8, 1);
            @memset(text, 'x');
            var reply = try msg.Message.text(d.arena, .assistant, text);
            reply.stopReason = .stop;
            return reply;
        }
    };
    const temp = @import("../store/fixture.zig");
    const dir = try temp.directory();
    defer temp.cleanup(dir);
    var j = try Journal.init(t.allocator, .{ .name = dir }, "/", "tight");
    defer j.deinit();
    var peer = Fake{};
    const router: routing.Router = .{ .ctx = &peer, .id = "auto", .targets = &.{ .{ .id = "large", .contextWindow = 50000 }, .{ .id = "small", .contextWindow = 1024 } }, .route = Peer.route };
    var s: Session = .{ .gpa = t.allocator, .cwd = "/", .system = "instructions", .registry = &.{}, .router = &router, .journal = &j, .model = .{ .id = "auto", .virtual = true }, .provider = .{ .ctx = &peer, .send = Peer.send }, .compaction = .{ .enabled = true, .keepRecentTokens = 1, .reserveTokens = 1 } };
    defer s.deinit();
    _ = try s.prompt(prompt);
    try s.queue(.steer, prompt);
    const frame = @import("../limits.zig").max.frame;
    j.index.id_bytes = frame - 5 * 32;
    const answer = try s.prompt(prompt);
    try t.expectEqualStrings("small", answer.model.?);
    try t.expect(j.index.id_bytes == frame and peer.routes == 3 and peer.sent == 3 and s.pendingCount() == 0);
}

test "a queued virtual to literal switch admits both journal changes, input and answer together" {
    const Peer = struct {
        room: usize,
        starts: usize = 0,
        sends: usize = 0,
        fn next(ctx: ?*anyopaque, s: *Session) !void {
            const p: *@This() = @ptrCast(@alignCast(ctx.?));
            s.journal.?.index.id_bytes = @import("../limits.zig").max.frame - p.room * 32;
            s.model = .{ .id = "literal" };
        }
        fn send(ctx: *anyopaque, _: request.Request, d: *chat.Decoder) !?msg.Message {
            const p: *@This() = @ptrCast(@alignCast(ctx));
            p.sends += 1;
            return .{ .role = .assistant, .provider = "local", .model = d.model.id, .stopReason = .stop };
        }
        fn count(ctx: *anyopaque, e: @import("../protocol/events.zig").Event) !void {
            const p: *@This() = @ptrCast(@alignCast(ctx));
            if (e.type == .turn_start) p.starts += 1;
        }
    };
    const temp = @import("../store/fixture.zig");
    for ([_]usize{ 3, 4 }) |room| {
        const dir = try temp.directory();
        defer temp.cleanup(dir);
        var j = try Journal.init(t.allocator, .{ .name = dir }, "/", "boundary");
        defer j.deinit();
        var peer = Peer{ .room = room };
        var route = Fake{};
        const router: routing.Router = .{ .ctx = &route, .id = "auto", .targets = &.{.{ .id = "child", .contextWindow = 2000 }}, .route = Fake.pick };
        var s: Session = .{ .gpa = t.allocator, .cwd = "/", .system = "test", .registry = &.{}, .journal = &j, .model = .{ .id = "auto", .virtual = true }, .router = &router, .provider = .{ .ctx = &peer, .send = Peer.send }, .hooks = .{ .ctx = &peer, .prepareNext = Peer.next } };
        defer s.deinit();
        try s.bind(.{ .listeners = &.{.{ .ctx = &peer, .notify = Peer.count }} });
        try s.queue(.follow_up, .{ .role = .user, .content = &.{.{ .text = "later question" }} });
        const answer = try s.prompt(prompt);
        const accepted = room == 4;
        try t.expectEqualStrings(if (accepted) "literal" else "child", answer.model.?);
        try t.expectEqual(@as(usize, if (accepted) 2 else 1), peer.sends);
        try t.expectEqual(peer.sends, peer.starts);
        try t.expectEqual(@as(usize, @intFromBool(!accepted)), s.pendingCount());
        try t.expect(j.saved.virtual != accepted);
        if (accepted) {
            try t.expectEqual(@import("../limits.zig").max.frame, j.index.id_bytes);
        } else {
            var pool = std.heap.ArenaAllocator.init(t.allocator);
            defer pool.deinit();
            try t.expectEqualStrings("later question", (try s.peek(pool.allocator()))[0].content[0].text);
        }
    }
}

test "capacity reserves the physical answer before consuming a queued input" {
    const Wide = struct {
        const body: [512]u8 = @splat('t');
        const id = &body;
        fn route(_: *anyopaque, _: std.mem.Allocator, _: routing.Query) !routing.Decision {
            return .{ .id = id, .thinking = .off };
        }
        fn send(ctx: *anyopaque, _: request.Request, _: *chat.Decoder) !?msg.Message {
            Fake.get(ctx).sent += 1;
            return .{ .role = .assistant, .stopReason = .stop };
        }
    };
    var peer = Fake{};
    const router: routing.Router = .{ .ctx = &peer, .id = "auto", .targets = &.{.{ .id = Wide.id, .contextWindow = 50000 }}, .route = Wide.route };
    var s: Session = .{ .gpa = t.allocator, .cwd = "/", .system = "instructions", .registry = &.{}, .router = &router, .model = .{ .id = "auto", .virtual = true }, .provider = .{ .ctx = &peer, .send = Wide.send }, .compaction = .{ .enabled = true } };
    defer s.deinit();
    _ = try s.prompt(prompt);
    const leaf = s.leaf();
    try s.queue(.steer, prompt);
    const short = try msg.Entry.ownedSize(s.gpa, .{ .role = .assistant, .provider = "local", .api = "openai-completions", .model = "auto", .thinkingLevel = "off", .stopReason = .stop, .rawStopReason = "stop" });
    const state_room = try @import("../store/route_state.zig").reservation(&s);
    s.history.bytes = @import("../limits.zig").max.history - state_room - short - 2 * try msg.Entry.ownedSize(s.gpa, prompt);
    try t.expectError(error.HistoryLimitExceeded, s.prompt(prompt));
    try t.expect(s.pendingCount() == 1 and s.leaf() == leaf and peer.sent == 1);
}

test "literal level changes reserve an answer before consuming steering without auto compaction" {
    const Peer = struct {
        fn send(ctx: *anyopaque, _: request.Request, _: *chat.Decoder) !?msg.Message {
            Fake.get(ctx).sent += 1;
            return .{ .role = .assistant, .stopReason = .stop };
        }
    };
    var peer = Fake{};
    var s: Session = .{ .gpa = t.allocator, .cwd = "/", .system = "instructions", .registry = &.{}, .model = .{ .id = "literal" }, .provider = .{ .ctx = &peer, .send = Peer.send } };
    defer s.deinit();
    _ = try s.prompt(prompt);
    const leaf = s.leaf();
    const used = s.history.bytes;
    s.model.thinking = "high";
    try s.queue(.steer, prompt);
    const metadata = try @import("../store/memory.zig").selectionBytes(s.gpa, &s.history, s.model);
    s.history.bytes = @import("../limits.zig").max.history - metadata - 2 * try msg.Entry.ownedSize(s.gpa, prompt);
    try t.expectError(error.HistoryLimitExceeded, s.prompt(prompt));
    try t.expect(s.pendingCount() == 1 and s.leaf() == leaf and peer.sent == 1);
    s.history.bytes = used;
    _ = try s.prompt(prompt);
    try t.expect(s.pendingCount() == 0 and peer.sent == 2);
}

test "a startup note before model selection cannot produce an empty model_change" {
    var peer = Fake{};
    var s: Session = .{ .gpa = t.allocator, .cwd = "/", .system = "instructions", .registry = &.{}, .model = .{ .id = "" }, .provider = .{ .ctx = &peer, .send = Fake.send } };
    defer s.deinit();
    try s.appendStartup(&.{.{ .text = "note" }});
    try t.expect(s.history.selection == null and s.history.entries.items.len == 1);
    const router: routing.Router = .{ .ctx = &peer, .id = "auto", .targets = &.{.{ .id = "child", .contextWindow = 2000, .maxThinking = .low, .images = false }}, .route = Fake.pick };
    s.model = .{ .id = "auto", .virtual = true };
    s.router = &router;
    _ = try s.prompt(prompt);
    try t.expect(s.history.entries.items[1].memory == .model_change);
    try t.expectEqualStrings("auto", s.history.entries.items[1].message.model.?);
}

test "capacity includes one pending virtual level change before committing any claimed input" {
    var peer = Fake{};
    const router: routing.Router = .{ .ctx = &peer, .id = "auto", .targets = &.{.{ .id = "child", .contextWindow = 2000, .maxThinking = .low, .images = false }}, .route = Fake.pick };
    var s: Session = .{ .gpa = t.allocator, .cwd = "/", .system = "instructions", .registry = &.{}, .router = &router, .model = .{ .id = "auto", .virtual = true, .thinking = "low" }, .provider = .{ .ctx = &peer, .send = Fake.send }, .compaction = .{ .enabled = true, .keepRecentTokens = 1, .reserveTokens = 1 } };
    defer s.deinit();
    _ = try s.prompt(prompt);
    const leaf = s.leaf();
    try s.queue(.steer, prompt);
    const previous = s.history.bytes;
    const room = try s.batchBytes(&.{ prompt, prompt }, s.model);
    s.history.bytes = @import("../limits.zig").max.history - room;
    s.model.thinking = "max";
    try t.expectError(error.HistoryLimitExceeded, s.prompt(prompt));
    try t.expect(s.pendingCount() == 1 and s.leaf() == leaf and peer.sent == 1);
    s.history.bytes = previous;
    _ = try s.prompt(prompt);
    try t.expect(s.pendingCount() == 0 and peer.sent == 2);
}

test "a custom first prompt stages router state until the assistant creates the journal" {
    const temp = @import("../store/fixture.zig");
    const dir = try temp.directory();
    defer temp.cleanup(dir);
    var j = try Journal.init(t.allocator, .{ .name = dir }, "/", "custom");
    defer j.deinit();
    var peer = Fake{ .expect_reason = .continuation, .journal = &j };
    const router: routing.Router = .{ .ctx = &peer, .id = "auto", .targets = &.{.{ .id = "child", .contextWindow = 2000, .maxThinking = .low, .images = false }}, .route = Fake.pick };
    var s: Session = .{ .gpa = t.allocator, .cwd = "/", .system = "instructions", .registry = &.{}, .router = &router, .journal = &j, .model = .{ .id = "auto", .virtual = true }, .provider = .{ .ctx = &peer, .send = Fake.send } };
    defer s.deinit();
    try s.bind(.{ .listeners = &.{.{ .ctx = &peer, .notify = Fake.observe }} });
    const answer = try s.prompt(.{ .role = .custom, .content = &.{.{ .text = "start" }} });
    try t.expect(answer.stopReason == .stop and peer.sent == 1 and peer.events == 1);
    const rows = j.index.nodes.items;
    try t.expect(rows[rows.len - 2].kind == .custom and rows[rows.len - 1].role == .assistant);
    for (s.history.entries.items) |entry| try t.expect(rows[entry.source.?].role == entry.message.role);
}

test "a physical target cannot relax an explicit output limit" {
    for ([_]bool{ false, true }) |enabled| for ([_]?u32{ 192, null, 32 }) |limit| {
        var peer = Fake{};
        const router: routing.Router = .{ .ctx = &peer, .id = "auto", .targets = &.{.{ .id = "child", .contextWindow = 2000, .maxThinking = .low, .images = false, .maxTokens = limit }}, .route = Fake.pick };
        var s: Session = .{ .gpa = t.allocator, .cwd = "/", .system = "instructions", .registry = &.{}, .router = &router, .model = .{ .id = "auto", .virtual = true, .output_limit = 64 }, .provider = .{ .ctx = &peer, .send = Fake.send }, .compaction = .{ .enabled = enabled, .maxTokens = 1000, .keepRecentTokens = 1, .reserveTokens = 1 } };
        defer s.deinit();
        _ = try s.prompt(prompt);
        try t.expectEqual(@as(?u64, @min(limit orelse 64, 64)), peer.limit);
    };
}

test "only the physical target reaches preflight, key resolution and direct provider replies" {
    var peer = Fake{};
    const router: routing.Router = .{ .ctx = &peer, .id = "auto", .targets = &.{.{ .id = "child", .contextWindow = 2000, .maxThinking = .low, .images = false }}, .route = Fake.pick };
    var s: Session = .{ .gpa = t.allocator, .cwd = "/", .system = "instructions", .registry = &.{}, .router = &router, .model = .{ .id = "auto", .virtual = true, .thinking = "high" }, .provider = .{ .ctx = &peer, .check = Fake.check, .credential = Fake.key, .send = Fake.send } };
    defer s.deinit();
    const answer = try s.prompt(prompt);
    try t.expectEqualStrings("child", answer.model.?);
    try t.expectEqualStrings("service-alias", answer.responseModel.?);
    try t.expectEqualStrings("low", answer.thinkingLevel.?);
    try t.expectEqualStrings("high", s.model.thinking);
    peer.deny = true;
    const denied = try s.prompt(prompt);
    try t.expectEqualStrings("PhysicalModelUnavailable", denied.errorMessage.?);
    try t.expectEqualStrings(routing.api, denied.api.?);
    try t.expect(denied.usage == null and peer.checks == 2 and peer.keys == 1 and peer.sent == 1);
    s.model.virtual = false;
    try t.expectError(error.UnroutedVirtualModel, s.prompt(prompt));
    try t.expect(peer.checks == 2 and peer.sent == 1);
}
