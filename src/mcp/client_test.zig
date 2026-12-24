//! In-process transports and a temporary private store; no account or live network.
const std = @import("std");
const mcp = @import("../mcp.zig");
const os = @import("../platform.zig");
const fixture = @import("../store/fixture.zig");
const auth = mcp.auth;
const t = std.testing;
const Allocator = std.mem.Allocator;
const Bytes = []const u8;

const Fake = struct {
    gate: @import("../runtime.zig").Gate = .{},
    opens: usize = 0,
    closes: usize = 0,
    calls: usize = 0,
    discoveries: usize = 0,
    initialized: usize = 0,
    notification: ?mcp.Reply = null,
    hello: Bytes = "{\"protocolVersion\":\"2025-11-25\",\"capabilities\":{\"tools\":{},\"resources\":{}}}",
    resource: ?Bytes = null,
    rotations: usize = 0,
    rejected: usize = 0,
    slow: bool = false,
    rotating: bool = false,
    release: bool = false,
    wait_close: bool = false,
    shutdown: ?*const os.Cancel = null,
    behavior: enum { transient, repeated, timeout, expired, always_expired, plain_404, reject, silent, discover_timeout, unauthorized, scope, combined } = .transient,

    fn client(self: *Fake) mcp.Client {
        return .{ .gpa = t.allocator, .transport = .{ .kind = .http, .ctx = self, .open = open } };
    }
    fn open(ctx: *anyopaque, _: mcp.Protocol, _: mcp.Stop) !mcp.Channel {
        const self: *Fake = @ptrCast(@alignCast(ctx));
        self.gate.lock();
        defer self.gate.unlock();
        self.opens += 1;
        return .{ .ctx = self, .send = send, .close = close };
    }
    fn close(ctx: *anyopaque) void {
        const self: *Fake = @ptrCast(@alignCast(ctx));
        self.gate.lock();
        defer self.gate.unlock();
        self.closes += 1;
    }
    fn await(self: *Fake, flag: *const bool) !void {
        self.gate.lock();
        defer self.gate.unlock();
        const start = os.nowMs(.MONOTONIC);
        while (!flag.*) {
            if (os.nowMs(.MONOTONIC) - start > 5000) return error.WaitTimeout;
            try self.gate.waitCancellable(null);
        }
    }
    fn unblock(self: *Fake) void {
        self.gate.lock();
        defer self.gate.unlock();
        self.release = true;
        self.gate.wake();
    }
    fn send(ctx: *anyopaque, _: Allocator, request: mcp.Request, token: ?Bytes, stop: mcp.Stop) !mcp.Reply {
        const self: *Fake = @ptrCast(@alignCast(ctx));
        self.gate.lock();
        defer self.gate.unlock();
        const ok: mcp.Reply = .{ .result = "{}" };
        switch (request) {
            .initialize => return switch (self.behavior) {
                .reject, .discover_timeout => .rejected,
                .silent => error.Timeout,
                else => .{ .result = self.hello },
            },
            .initialized => {
                self.initialized += 1;
                return self.notification orelse ok;
            },
            .discover => {
                self.discoveries += 1;
                if (self.behavior == .discover_timeout) return error.Timeout;
                if (self.opens == 1 and self.behavior == .reject) return error.McpConnectionClosed;
                return .{ .result = self.hello };
            },
            .operation => |op| if (op.method == .@"resources/read" and self.resource != null) {
                self.calls += 1;
                return .{ .result = self.resource.? };
            } else if (op.method == .@"tools/call" and std.mem.eql(u8, op.params, "{\"name\":\"a-b\",\"arguments\":{}}")) {
                self.calls += 1;
                return .{ .result = "{\"content\":[{\"type\":\"text\",\"text\":\"mapped\"}]}" };
            } else if (std.mem.eql(u8, op.params, "{\"slow\":true}")) {
                self.slow = true;
                self.gate.wake();
                while (!self.release) try self.gate.waitCancellable(stop.caller);
                return ok;
            },
        }
        self.calls += 1;
        switch (self.behavior) {
            .timeout => return error.Timeout,
            .plain_404 => return .{ .http = .{ .status = 404 } },
            .transient, .repeated => if (self.calls == 1 or self.behavior == .repeated) return .{ .http = .{ .status = 503 } },
            .expired => if (self.calls == 1) return .{ .http = .{ .status = 404, .session_sent = true } },
            .always_expired => return error.McpSessionExpired,
            .scope => return .{ .http = .{ .status = 403, .insufficient_scope = true } },
            .combined => return .{ .http = .{ .status = if (self.calls == 2) 503 else 401 } },
            .unauthorized => if (std.mem.eql(u8, token orelse return error.MissingGrant, "first")) {
                self.shutdown = stop.shutdown;
                self.rejected += 1;
                self.gate.wake();
                const start = os.nowMs(.MONOTONIC);
                while (self.rejected < 2 and !self.release) {
                    if (os.nowMs(.MONOTONIC) - start > 5000) return error.WaitTimeout;
                    try self.gate.waitCancellable(stop.caller);
                }
                return .{ .http = .{ .status = 401 } };
            },
            else => {},
        }
        return ok;
    }
    fn rotate(ctx: *anyopaque, _: Allocator, _: Bytes, scope: Bytes) !auth.Tokens {
        const self: *Fake = @ptrCast(@alignCast(ctx));
        self.gate.lock();
        defer self.gate.unlock();
        self.rotations += 1;
        self.rotating = true;
        self.gate.wake();
        const start = os.nowMs(.MONOTONIC);
        while (!self.release and !(self.wait_close and self.shutdown.?.stopped())) {
            if (os.nowMs(.MONOTONIC) - start > 5000) return error.WaitTimeout;
            try self.gate.waitCancellable(null);
        }
        return .{ .access = "second", .refresh = "replacement", .scope = scope };
    }
};

test "capabilities are connection-local; a bad version closes before notification" {
    var pool = std.heap.ArenaAllocator.init(t.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var fake = Fake{ .hello = "{\"protocolVersion\":\"bad\",\"capabilities\":{}}" };
    defer fake.gate.deinit();
    var client = fake.client();
    defer client.deinit();
    client.config.prompts = false;
    try t.expectError(error.McpCapabilityDisabled, client.request(a, .@"prompts/list", "{}", &.{}));
    var cancel: os.Cancel = .{};
    cancel.stop();
    try t.expectError(error.Aborted, client.request(a, .@"tools/list", "{}", &cancel));
    try t.expectEqual(0, fake.opens);
    try t.expectError(error.McpUnsupportedVersion, client.request(a, .@"tools/list", "{}", &.{}));
    try t.expect(fake.initialized == 0 and fake.closes == 1 and fake.discoveries == 0);
    fake.hello = "{\"protocolVersion\":\"2025-06-18\",\"capabilities\":{\"resources\":{}}}";
    try t.expectError(error.McpCapabilityUnavailable, client.request(a, .@"tools/call", "{}", &.{}));
    try t.expect(fake.initialized == 1 and fake.calls == 0);
    const text: [mcp.tools.max_text + 1]u8 = @splat('x');
    fake.resource = try a.print("{{\"contents\":[{{\"uri\":\"demo:a\",\"text\":\"{s}\"}}]}}", .{&text});
    try t.expectError(error.UnsupportedMcpContent, client.readText(a, "demo:b", &.{}));
    const result = try client.readText(a, "demo:a", &.{});
    try t.expect(std.mem.find(u8, result.content[0].text, "1 chars truncated") != null);
    try t.expect(fake.initialized == 1 and fake.calls == 2);
}

test "initialized preserves authorization and consumes at most one reconnect before operation" {
    var pool = std.heap.ArenaAllocator.init(t.allocator);
    defer pool.deinit();
    var fake = Fake{ .notification = .{ .http = .{ .status = 404, .session_sent = true } } };
    defer fake.gate.deinit();
    var client = fake.client();
    defer client.deinit();
    const a = pool.allocator();
    try t.expectError(error.McpSessionExpired, client.request(a, .@"tools/call", "{}", &.{}));
    try t.expect(fake.initialized == 2 and fake.closes == 2 and fake.calls == 0);
    fake.notification = .{ .http = .{ .status = 401 } };
    try t.expectError(error.McpAuthorizationRequired, client.request(a, .@"tools/call", "{}", &.{}));
    try t.expect(fake.initialized == 3 and fake.closes == 3 and fake.calls == 0);
    fake.notification = .{ .http = .{ .status = 202 } };
    _ = try client.request(a, .@"tools/list", "{}", &.{});
    try t.expect(fake.initialized == 4 and fake.calls == 2);
}

test "mapped tool resolves the remote name only on its own server" {
    var pool = std.heap.ArenaAllocator.init(t.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var fake = Fake{};
    defer fake.gate.deinit();
    var client = fake.client();
    defer client.deinit();
    var names = try mcp.tools.Names.init(a, &.{ "one", "two" });
    const id = try names.add("one", "a-b");
    try t.expectError(error.WrongMcpServer, client.callTool(a, &names, "two", id, "{}", null, &.{}));
    try t.expectEqual(0, fake.opens);
    const result = try client.callTool(a, &names, "one", id, "{}", null, &.{});
    try t.expectEqualStrings("mapped", result.content[0].text);
    try t.expectEqual(1, fake.calls);
}

test "read-only HTTP has one retry; no tool replay on timeout, 503 or plain 404" {
    var pool = std.heap.ArenaAllocator.init(t.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var fake: Fake = .{};
    defer fake.gate.deinit();
    var client = fake.client();
    defer client.deinit();
    _ = try client.request(a, .@"tools/list", "{}", &.{});
    try t.expect(fake.calls == 2 and fake.opens == 1);
    fake.behavior = .repeated;
    try t.expectError(error.McpHttpFailure, client.request(a, .@"resources/read", "{}", &.{}));
    try t.expectError(error.McpHttpFailure, client.request(a, .@"tools/call", "{}", &.{}));
    fake.behavior = .timeout;
    try t.expectError(error.Timeout, client.request(a, .@"tools/call", "{}", &.{}));
    fake.behavior = .plain_404;
    try t.expectError(error.McpHttpFailure, client.request(a, .@"tools/call", "{}", &.{}));
    try t.expect(fake.calls == 7 and fake.opens == 1);
    fake.behavior = .always_expired;
    try t.expectError(error.McpSessionExpired, client.request(a, .@"tools/call", "{}", &.{}));
    try t.expect(fake.calls == 9 and fake.opens == 2 and fake.closes == 2);
}

test "only explicit stdio rejection in auto mode permits a single stateless restart" {
    var pool = std.heap.ArenaAllocator.init(t.allocator);
    defer pool.deinit();
    for (0..4) |i| {
        var fake = Fake{ .behavior = switch (i) {
            1 => .silent,
            2 => .discover_timeout,
            else => .reject,
        } };
        defer fake.gate.deinit();
        var client = fake.client();
        defer client.deinit();
        client.transport.kind = .stdio;
        if (i == 3) client.protocol = .handshake;
        const response = client.request(pool.allocator(), .@"tools/list", "{}", &.{});
        if (i == 0) {
            _ = try response;
            try t.expect(fake.opens == 2 and fake.closes == 1 and fake.discoveries == 2 and fake.initialized == 0);
        } else {
            if (i == 3) try t.expectError(error.McpInitializeRejected, response) else try t.expectError(error.Timeout, response);
            try t.expect(fake.opens == 1 and fake.closes == 1);
        }
    }
}

const Call = struct {
    client: *mcp.Client,
    slow: bool = false,
    failure: ?anyerror = null,
    cancel: os.Cancel = .{},
    fn run(self: *Call) void {
        var pool = std.heap.ArenaAllocator.init(t.allocator);
        defer pool.deinit();
        _ = self.client.request(pool.allocator(), .@"tools/call", if (self.slow) "{\"slow\":true}" else "{}", &self.cancel) catch |err| {
            self.failure = err;
        };
    }
};

test "expired client is detached but retains its outstanding lease" {
    var fake: Fake = .{ .behavior = .expired };
    defer fake.gate.deinit();
    var client = fake.client();
    defer client.deinit();
    var slow: Call = .{ .client = &client, .slow = true };
    {
        const thread = try std.Thread.spawn(.{}, Call.run, .{&slow});
        defer thread.join();
        defer fake.unblock();
        try fake.await(&fake.slow);
        var fast: Call = .{ .client = &client };
        fast.run();
        try t.expect(fast.failure == null and fake.calls == 2 and fake.opens == 2 and fake.closes == 0);
    }
    try t.expect(slow.failure == null and fake.closes == 1);
    client.close();
    try t.expectEqual(2, fake.closes);
}

test "concurrent 401s share one rotation, cancelled lock waiters do not abort it, and close drains saving" {
    for ([_]bool{ false, true }) |closing| {
        const path = try fixture.directory();
        defer fixture.cleanup(path);
        const store = try auth.Store.init(.{ .name = path }, "example", "https://example.invalid/mcp");
        try store.set(.{ .access = "first", .refresh = "old", .scope = "read" }, .{});
        var fake: Fake = .{ .behavior = .unauthorized, .wait_close = closing };
        defer fake.gate.deinit();
        var client = fake.client();
        defer client.deinit();
        client.authorization = .{ .store = store, .ctx = &fake, .rotate = Fake.rotate };
        var one: Call = .{ .client = &client };
        var two: Call = .{ .client = &client };
        {
            const first = try std.Thread.spawn(.{}, Call.run, .{&one});
            defer first.join();
            defer fake.unblock();
            const second = try std.Thread.spawn(.{}, Call.run, .{&two});
            defer second.join();
            defer fake.unblock();
            try fake.await(&fake.rotating);
            var contended = std.atomic.Value(bool).init(false);
            var waiting = fake.client();
            defer waiting.deinit();
            var observer = store;
            observer.contended = &contended;
            waiting.authorization = .{ .store = observer, .ctx = &fake, .rotate = Fake.rotate };
            var extra: Call = .{ .client = &waiting };
            const waiter = try std.Thread.spawn(.{}, Call.run, .{&extra});
            const start = os.nowMs(.MONOTONIC);
            while (!contended.load(.acquire) and os.nowMs(.MONOTONIC) - start < 1500) {
                var fds: [0]std.c.pollfd = .{};
                _ = std.c.poll(&fds, 0, 1);
            }
            extra.cancel.stop();
            waiter.join();
            try t.expect(contended.load(.acquire) and os.nowMs(.MONOTONIC) - start < 2500);
            try t.expect(extra.failure != null and extra.failure.? == error.Aborted);
            if (closing) client.close() else fake.unblock();
        }
        try t.expectEqual(1, fake.rotations);
        if (!closing) try t.expect(one.failure == null and two.failure == null and fake.calls == 4);
        var pool = std.heap.ArenaAllocator.init(@import("../auth/key.zig").private);
        defer pool.deinit();
        const stored = try store.get(pool.allocator(), .{});
        try t.expect(stored.version == 2 and std.mem.eql(u8, stored.access, "second") and std.mem.eql(u8, stored.scope, "read"));
        if (!closing) {
            fake.behavior = .scope;
            var blocked: Call = .{ .client = &client };
            blocked.run();
            try t.expect(blocked.failure != null and blocked.failure.? == error.McpAuthorizationRequired and fake.rotations == 1);
        }
    }
}

test "one authentication retry across a transient HTTP retry" {
    const path = try fixture.directory();
    defer fixture.cleanup(path);
    const store = try auth.Store.init(.{ .name = path }, "example", "https://example.invalid/mcp");
    try store.set(.{ .access = "first", .refresh = "initial", .scope = "write read" }, .{});
    var fake: Fake = .{ .behavior = .combined, .release = true };
    defer fake.gate.deinit();
    var client = fake.client();
    defer client.deinit();
    client.authorization = .{ .store = store, .ctx = &fake, .rotate = Fake.rotate };
    var pool = std.heap.ArenaAllocator.init(t.allocator);
    defer pool.deinit();
    try t.expectError(error.McpAuthorizationRequired, client.request(pool.allocator(), .@"tools/list", "{}", &.{}));
    try t.expect(fake.calls == 3 and fake.rotations == 1);
}
