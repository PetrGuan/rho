//! One opt-in idle refresh of the last normal RPC request. No autonomous retry.
//! Pi ai/src/cache-warming.ts, coding-agent/src/core/{cache-warmer,sdk}.ts (MIT, Earendil Inc.).
const std = @import("std");
const msg = @import("protocol/message.zig");
const wire = @import("protocol/wire.zig");
const chat = @import("providers/chat.zig");
const request = @import("providers/request.zig");
const os = @import("platform.zig");
const Session = @import("session.zig").Session;
const limits = @import("limits.zig");
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
const idle_ms = 30 * 60 * 1000;
const Digest = [32]u8;

pub const Policy = struct {
    ttlMs: u32,
    input: f64,
    output: f64,
    cacheRead: f64,
    cacheWrite: f64,

    pub fn parse(a: Allocator, raw: Bytes) !Policy {
        const v = try wire.parseLimited(a, raw, 4096);
        if (v != .object or v.object.count() != 5) return error.InvalidCacheWarming;
        const ttl = try wire.number(v, "ttlMs") orelse return error.InvalidCacheWarming;
        if (ttl <= 10000 or ttl >= 2000000) return error.InvalidCacheWarming;
        var policy: Policy = undefined;
        policy.ttlMs = @intCast(ttl);
        inline for (.{ "input", "output", "cacheRead", "cacheWrite" }) |key| {
            const field = wire.field(v, key) orelse return error.InvalidCacheWarming;
            const rate: f64 = switch (field) {
                .integer => @floatFromInt(field.integer),
                .float => field.float,
                else => return error.InvalidCacheWarming,
            };
            if (!std.math.isFinite(rate) or rate < 0 or rate > 1_000_000) return error.InvalidCacheWarming;
            @field(policy, key) = rate;
        }
        return policy;
    }
    fn delay(self: Policy) u32 {
        return @min(self.ttlMs * 9 / 10, self.ttlMs - 10000);
    }
    pub fn decide(self: Policy, tokens: u64) Decision {
        const prompt: f64 = @floatFromInt(tokens);
        const hit = self.cacheRead / 1e6 * prompt;
        const miss = if (self.cacheWrite > 0) prompt * self.cacheWrite / 1e6 else self.input / 1e6 * prompt;
        const cost = hit + self.output / 1e6;
        const extra = @max(0, miss - hit);
        return .{ .warmCost = cost, .missCost = extra, .warm = 0.15 * extra - cost >= 0.05 };
    }
};

pub const Decision = struct { warmCost: f64, missCost: f64, warm: bool };
const Plan = struct {
    generation: u64,
    run: u64,
    started: i64,
    window: request.Dispatch,
    decision: Decision,
    count: usize,
    limit: ?u32,
    digest: Digest,
};

// Shallow copies are fine. Replacing a source, reprojecting images, or changing
// the exact payload must invalidate the candidate without retaining another transcript.
fn fingerprint(items: []const msg.Entry, body: Bytes) ?Digest {
    var hash = std.crypto.hash.sha2.Sha256.init(.{});
    for (items) |entry| {
        const position = entry.source orelse return null;
        hash.update(std.mem.asBytes(&position));
    }
    hash.update(body);
    return hash.finalResult();
}

pub const Warmer = struct {
    model: Bytes,
    policy: Policy,
    plan: ?Plan = null,
    ctx: ?*anyopaque = null,
    decide: ?*const fn (?*anyopaque, Decision, *const os.Cancel) anyerror!bool = null,

    fn sameRoute(self: *const Warmer, model: chat.Model) bool {
        return std.mem.eql(u8, model.provider, "local") and std.mem.eql(u8, self.model, model.id);
    }
    // Only the prompt worker writes a new plan. The owner reads it after join.
    pub fn remember(self: *Warmer, s: *const Session, started: i64, model: chat.Model, items: []const msg.Entry, body: Bytes, answer: msg.Message) void {
        self.plan = null;
        if (s.hooks.transform != null or !self.sameRoute(model) or !model.same(answer) or answer.stopReason != .stop) return;
        for (answer.content) |part| if (part == .call) return;
        const usage = answer.usage orelse return;
        // The caller has confirmed prompt tokens; a missing output count is immaterial here.
        if (usage.overflowed == true or answer.requestOutcomeUnknown == true) return;
        const prompt = usage.input +| usage.cacheRead +| usage.cacheWrite;
        if (prompt == 0 or prompt > std.math.maxInt(i64)) return;
        const decision = self.policy.decide(prompt);
        if (!decision.warm and self.decide == null) return;
        const delay = self.policy.delay();
        const due = std.math.add(i64, started, delay) catch return;
        const latest = std.math.add(i64, started, @min(idle_ms - 1, delay + (self.policy.ttlMs - delay) / 2)) catch return;
        self.plan = .{ .generation = s.generation, .run = s.run_id, .started = started, .decision = decision, .count = items.len, .limit = model.output_limit, .digest = fingerprint(items, body) orelse return, .window = .{ .clock = s.clock, .due = due, .latest = latest } };
    }
    fn current(self: *const Warmer, s: *const Session, plan: Plan) bool {
        return s.generation == plan.generation and s.run_id == plan.run and self.sameRoute(s.model) and s.hooks.transform == null;
    }
    pub fn waitMs(self: *Warmer, s: *const Session) ?u32 {
        const plan = self.plan orelse return null;
        const now = plan.window.clock.now();
        if (!self.current(s, plan) or s.cancel.stopped() or now < plan.started or now > plan.window.latest) {
            self.plan = null;
            return null;
        }
        return @intCast(@max(0, plan.window.due - now));
    }
};

pub const Receipt = struct { model: Bytes, usage: msg.Usage };

fn validate(s: *Session, plan: Plan) !void {
    try s.cancel.check();
    const warmer = s.warming orelse return error.StaleCacheRequest;
    if (!warmer.current(s, plan) or warmer.plan == null or !std.meta.eql(warmer.plan.?.digest, plan.digest)) return error.StaleCacheRequest;
}

/// Runs in the idle session reservation, never through the tool or retry loop.
pub fn refresh(s: *Session, owned: Allocator) !Receipt {
    const warmer = s.warming orelse return error.StaleCacheRequest;
    const plan = warmer.plan orelse return error.StaleCacheRequest;
    try validate(s, plan);
    try plan.window.check();
    if (s.journal) |j| {
        if (j.file == null) return error.UnsavedSession;
        if (@hasDecl(@import("root"), "warmCheck")) @import("root").warmCheck();
        try j.check();
        try s.cancel.check();
        try j.requireRows(3); // Leave room for at least another user/assistant pair.
    } else try limits.check(s.history.bytes, 128 * 1024, limits.max.history);
    const allowed = if (warmer.decide) |decide| try decide(warmer.ctx, plan.decision, &s.cancel) else plan.decision.warm;
    try validate(s, plan);
    try plan.window.check();
    if (!allowed) return error.CacheWarmDeclined;
    var scratch = std.heap.ArenaAllocator.init(s.gpa);
    defer scratch.deinit();
    const a = scratch.allocator();
    const history = try s.history.visible(a);
    if (history.len <= plan.count) return error.StaleCacheRequest;
    const answer = history[plan.count].message;
    if (answer.role != .assistant or answer.stopReason != .stop or !s.model.same(answer)) return error.StaleCacheRequest;
    const prefix = history[0..plan.count];
    var model = s.model;
    {
        var original = std.heap.ArenaAllocator.init(s.gpa);
        defer original.deinit();
        model.output_limit = plan.limit;
        const key = fingerprint(prefix, try chat.request(original.allocator(), model, prefix)) orelse return error.StaleCacheRequest;
        if (!std.meta.eql(key, plan.digest)) return error.StaleCacheRequest;
    }
    try s.cancel.check();
    model.output_limit = 1;
    const body = try chat.request(a, model, prefix);
    var decoder = chat.Decoder.init(a, s.gpa, .{}, model);
    defer decoder.deinit();
    const result = request.send(s, a, &decoder, .{ .warm = .{ .body = body, .window = plan.window } }) catch |err| {
        s.request_uncertain = decoder.request_sent and !decoder.terminated();
        return err;
    };
    try validate(s, plan);
    if ((result.stopReason != .stop and result.stopReason != .length) or result.requestOutcomeUnknown == true or !model.same(result)) return error.InvalidWarmResponse;
    for (result.content) |part| if (part == .call) return error.InvalidWarmResponse;
    if (decoder.started and !decoder.has_usage) return error.MissingWarmUsage;
    const usage = msg.Usage.combine(null, result.usage) orelse return error.MissingWarmUsage;
    const actual = result.responseModel orelse model.id;
    if (!msg.validModel(actual)) return error.InvalidWarmResponse;
    return .{ .model = try owned.dupe(u8, actual), .usage = usage };
}

/// Joined and still current. The raw entry is the only publication, not an assistant turn.
pub fn commitMemory(s: *Session, receipt: Receipt) ![]u8 {
    const warmer = s.warming orelse return error.StaleCacheRequest;
    try validate(s, warmer.plan orelse return error.StaleCacheRequest);
    std.debug.assert(s.journal == null);
    const history = &s.history;
    const i = history.entries.items.len;
    _ = try history.append(s.gpa, .{ .role = .custom, .provider = "local", .model = receipt.model, .usage = receipt.usage, .timestamp = os.nowMs(.REALTIME) });
    errdefer history.undoAppend();
    history.entries.items[i].source = i;
    history.entries.items[i].memory = .cache_warm;
    var pool = std.heap.ArenaAllocator.init(s.gpa);
    defer pool.deinit();
    const row = try @import("store/memory.zig").change(pool.allocator(), history.entries.items, s.memory_id, i);
    const data = try s.gpa.dupe(u8, row.bytes);
    errdefer s.gpa.free(data);
    try s.cancel.check();
    history.hide(i);
    return data;
}

test "cache economics and pre-expiry margins use idle rates and a fixed horizon" {
    const t = std.testing;
    var policy = Policy{ .ttlMs = 300000, .input = 5, .output = 25, .cacheRead = 0.5, .cacheWrite = 6.25 };
    try t.expectEqual(270000, policy.delay());
    const unprofitable = policy.decide(100000);
    try t.expect(!unprofitable.warm);
    try t.expectApproxEqAbs(0.575, unprofitable.missCost, 1e-10);
    try t.expectApproxEqAbs(0.050025, unprofitable.warmCost, 1e-10);
    try t.expect(policy.decide(200000).warm);
    policy.ttlMs = 60000;
    try t.expectEqual(50000, policy.delay());
    policy.cacheWrite = 0;
    try t.expectApproxEqAbs(0.45, policy.decide(100000).missCost, 1e-10);
}

test "a late timer, decision or credential, changed prefix and cancelled response cannot publish a charge" {
    const t = std.testing;
    const Peer = struct {
        mode: enum { sleep, late_decision, late_credential, declined, changed_source, changed_text, changed_route, cancelled, server_error, replaced, late_abort, valid },
        now: i64 = 270000,
        calls: usize = 0,
        decisions: usize = 0,
        s: *Session = undefined,
        fn clock(p: ?*anyopaque) i64 {
            const self: *@This() = @ptrCast(@alignCast(p.?));
            return self.now;
        }
        fn decide(p: ?*anyopaque, decision: Decision, _: *const os.Cancel) !bool {
            const self: *@This() = @ptrCast(@alignCast(p.?));
            self.decisions += 1;
            try t.expect(decision.warm);
            switch (self.mode) {
                .late_decision => self.now = 285001,
                .changed_route => self.s.model.id = "different",
                .changed_text => self.s.history.entries.items[0].message.content = &.{.{ .text = "other" }},
                .changed_source => self.s.history.entries.items[0].source = 99,
                else => {},
            }
            return self.mode != .declined;
        }
        fn credential(p: *anyopaque, _: chat.Model, _: *const os.Cancel) !?request.Grant {
            const self: *@This() = @ptrCast(@alignCast(p));
            if (self.mode == .late_credential) self.now = 285001;
            return null;
        }
        fn send(p: *anyopaque, req: request.Request, decoder: *chat.Decoder) !?msg.Message {
            const self: *@This() = @ptrCast(@alignCast(p));
            self.calls += 1;
            try t.expect(req.credential == null and req.dispatch.?.latest == 285000);
            const body = try wire.parse(decoder.arena, req.body);
            try t.expectEqual(1, (try wire.number(body, "max_tokens")).?);
            try t.expectEqual(1, wire.field(body, "messages").?.array.items.len);
            if (self.mode == .cancelled or self.mode == .server_error) self.s.abort();
            if (self.mode == .server_error) return error.HttpServerError;
            if (self.mode == .replaced) self.s.generation += 1;
            return .{ .role = .assistant, .api = @import("providers/chat_context.zig").api, .provider = "local", .model = "m", .responseModel = "served", .stopReason = .length, .usage = .{ .cacheRead = 100, .output = 1, .totalTokens = 101 } };
        }
    };
    for (std.enums.values(@FieldType(Peer, "mode"))) |mode| {
        var peer = Peer{ .mode = mode };
        var warmer = Warmer{ .model = "m", .policy = .{ .ttlMs = 300000, .input = 10, .output = 25, .cacheRead = 0.5, .cacheWrite = 0 }, .ctx = &peer, .decide = Peer.decide };
        var s = Session{ .gpa = t.allocator, .system = "", .cwd = "/", .provider = .{ .ctx = &peer, .send = Peer.send, .credential = Peer.credential }, .model = .{ .id = "m" }, .clock = .{ .get = Peer.clock, .ctx = &peer }, .warming = &warmer };
        defer s.deinit();
        peer.s = &s;
        _ = try s.history.append(s.gpa, .{ .role = .user, .content = &.{.{ .text = "original" }} });
        s.history.entries.items[0].source = 0;
        var pool = std.heap.ArenaAllocator.init(s.gpa);
        defer pool.deinit();
        const a = pool.allocator();
        const original = try s.history.snapshot(a);
        const answer = msg.Message{ .role = .assistant, .api = @import("providers/chat_context.zig").api, .provider = "local", .model = "m", .responseModel = "served", .stopReason = .stop, .usage = .{ .input = 100000, .output = 2 } };
        warmer.remember(&s, 0, s.model, original, try chat.request(a, s.model, original), answer);
        _ = try s.history.append(s.gpa, answer);
        s.history.entries.items[1].source = 1;
        try t.expectEqual(0, warmer.waitMs(&s).?);
        if (mode == .sleep) peer.now = 285001;
        if (mode == .valid) peer.now = 285000;
        const trace = @import("telemetry.zig");
        var spans: [1]trace.Record = undefined;
        var memory = trace.Memory.init(&spans, &.{});
        defer memory.deinit();
        s.trace = memory.context();
        var job = try Session.Change.init(&s, .warm);
        defer job.deinit();
        switch (mode) {
            .sleep, .late_decision, .late_credential => try t.expectError(error.CacheDeadlineMissed, job.prepare()),
            .declined => try t.expectError(error.CacheWarmDeclined, job.prepare()),
            .changed_route, .changed_source, .changed_text, .replaced => try t.expectError(error.StaleCacheRequest, job.prepare()),
            .cancelled => try t.expectError(error.Aborted, job.prepare()),
            .server_error => try t.expectError(error.HttpServerError, job.prepare()),
            .late_abort => {
                try job.prepare();
                s.abort();
                try t.expectError(error.Aborted, job.apply());
            },
            .valid => {
                try job.prepare();
                const result = try job.apply();
                defer result.deinit(s.gpa);
                const row = try wire.parse(a, result.data.?);
                try t.expectEqualStrings("cache_warm", (try wire.str(row, "kind")).?);
                try t.expectEqualStrings("served", (try wire.str(row, "model")).?);
                try t.expectEqualStrings("m", s.model.id);
            },
        }
        var copy: [1]trace.Record = undefined;
        const snapshot = try memory.snapshot(&copy, &.{});
        try t.expectEqual(0, snapshot.dropped);
        try t.expectEqual(peer.calls + @as(usize, @intFromBool(mode == .late_credential)), snapshot.spans.len);
        for (snapshot.spans) |row| {
            try t.expectEqual(.warm, row.kind);
            try t.expectEqual(switch (mode) {
                .cancelled => trace.Status.aborted,
                .late_credential, .server_error => .@"error",
                else => .length,
            }, row.status.?);
            if (peer.calls == 1 and mode != .server_error) try t.expectEqual(101, row.meter.?.total);
        }
        try t.expectEqual(@as(usize, if (mode == .sleep) 0 else 1), peer.decisions);
        try t.expectEqual(@as(usize, switch (mode) {
            .cancelled, .server_error, .replaced, .late_abort, .valid => 1,
            else => 0,
        }), peer.calls);
        try t.expectEqual(@as(usize, if (mode == .valid) 3 else 2), s.history.entries.items.len);
        try t.expectEqual(2, s.history.count());
    }
}
