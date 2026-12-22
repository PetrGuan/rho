//! Non-installed login host: no credential files, browser launcher, service URL or outbound requests.
const std = @import("std");
const c = std.c;
const os = @import("platform.zig");
const auth = @import("auth/store.zig");
const sync = @import("auth/runtime.zig");
const login = @import("auth/login.zig");
const Clock = @import("runtime.zig").Clock;
const Bytes = []const u8;
const fixture = auth.Credential{ .oauth = .{ .access = "synthetic-only", .refresh = "synthetic-refresh", .expires = 1 } };
const Action = enum { pending, slow_down, given, complete, failed };
const Script = struct {
    mode: enum { idle, mismatch, cancelled, device, browser, manual, either },
    lazy: bool = true,
    twice: bool = false,
    fail_load: bool = false,
    fail_notify: bool = false,
    hold_peer: bool = false,
    hold_notify: enum { off, wait, remaining } = .off,
    exchange: enum { ok, failure, wait } = .ok,
    port: u16 = 0,
    expires_ms: u32 = 5000,
    wait_first: bool = true,
    interval_ms: ?u32 = null,
    given_ms: ?u32 = null,
    actions: []const Action = &.{.complete},
    live: bool = false,
};

const Host = struct {
    script: Script,
    fd: c_int,
    loads: u32 = 0,
    starts: u32 = 0,
    exchanges: u32 = 0,
    writes: u32 = 0,
    received: ?enum { browser, manual } = null,
    now: i64 = 0,
    polls: [64]i64 = undefined,
    count: usize = 0,

    fn from(ctx: *anyopaque) *Host {
        return @ptrCast(@alignCast(ctx));
    }
    fn load(ctx: *anyopaque, _: auth.Provider, _: *const os.Cancel) !sync.Login {
        const self = from(ctx);
        self.loads += 1;
        if (self.script.fail_load) return error.ProviderUnavailable;
        return .{ .ctx = self, .acquire = acquire };
    }
    fn time(ctx: ?*anyopaque) i64 {
        return from(ctx.?).now;
    }
    fn sleep(ctx: ?*anyopaque, ms: u32) !void {
        from(ctx.?).now += ms;
    }
    fn poll(ctx: *anyopaque, window: login.Window) !login.Device.Result {
        const self = from(ctx);
        if (self.count >= self.polls.len or self.count >= self.script.actions.len) return error.UnexpectedPoll;
        const action = self.script.actions[self.count];
        self.polls[self.count] = window.clock.now();
        self.count += 1;
        if (self.script.live and self.fd >= 0) try os.write(self.fd, "poll\n");
        return switch (action) {
            .pending => .pending,
            .slow_down => .{ .slow_down = null },
            .given => .{ .slow_down = self.script.given_ms },
            .complete => .{ .complete = fixture },
            .failed => error.AuthorizationDenied,
        };
    }
    fn notify(ctx: *anyopaque, uri: Bytes, nonce: Bytes, window: login.Window) !void {
        const self = from(ctx);
        if (self.fd < 3) return error.MissingTestChannel;
        try os.write(self.fd, uri);
        try os.write(self.fd, " ");
        try os.write(self.fd, nonce);
        try os.write(self.fd, "\n");
        if (self.script.fail_notify) return error.FakeLaunchFailure;
        switch (self.script.hold_notify) {
            .off => {},
            .wait => while (true) try window.wait(20),
            .remaining => while (true) {
                _ = try window.remaining();
                _ = try ready(self.fd, 20);
            },
        }
    }
    fn complete(ctx: *anyopaque, _: Bytes, code: Bytes, window: login.Window) !auth.Credential {
        const self = from(ctx);
        self.exchanges += 1;
        self.received = if (std.mem.eql(u8, code, "fixture+browser")) .browser else if (std.mem.eql(u8, code, "fixture-manual")) .manual else return error.UnexpectedInput;
        switch (self.script.exchange) {
            .ok => {},
            .failure => return error.FakeExchangeFailure,
            .wait => {
                try os.write(self.fd, "claimed\n");
                while (!try ready(self.fd, 0)) try window.wait(10);
                try ack(self.fd);
            },
        }
        return fixture;
    }
    fn acquire(ctx: *anyopaque, _: auth.Provider, cancel: *const os.Cancel) !auth.Credential {
        const self = from(ctx);
        self.starts += 1;
        const s = self.script;
        if (s.mode == .device) {
            const device = login.Device{ .ctx = self, .poll = poll, .expires_ms = s.expires_ms, .interval_ms = s.interval_ms, .wait_first = s.wait_first };
            return device.run(if (s.live) .{} else Clock{ .ctx = self, .get = time, .sleep = sleep }, cancel);
        }
        const redirect = login.Redirect{ .mode = switch (s.mode) {
            .browser => .browser,
            .manual => .manual,
            .either => .either,
            else => return error.UnexpectedLogin,
        }, .ctx = self, .notify = notify, .complete = complete, .port = s.port, .timeout_ms = s.expires_ms };
        return redirect.run(cancel);
    }
    fn save(ctx: *anyopaque, id: auth.Provider, action: sync.Change, _: bool, cancel: *const os.Cancel) !auth.Outcome {
        try cancel.check();
        if (id != .openai or action != .login or action.login != .oauth or !std.mem.eql(u8, action.login.oauth.access, fixture.oauth.access)) return error.UnexpectedWrite;
        from(ctx).writes += 1;
        return .committed;
    }
    fn inspect(ctx: *anyopaque, _: auth.Provider, _: *const os.Cancel) !sync.Availability {
        if (from(ctx).writes == 0) return .{};
        return .{ .stored = .oauth, .configured = true, .available_models = 1 };
    }
    fn run(self: *Host) !Bytes {
        var entry = login.Entry{ .provider = .openai, .source = if (self.script.lazy) .{ .lazy = .{ .ctx = self, .load = load } } else .{ .registered = .{ .ctx = self, .acquire = acquire } } };
        var owner = sync.Owner{ .storage = .{ .ctx = self, .write = save } };
        defer owner.deinit();
        defer owner.close();
        const runtime = try owner.replace(.{ .ctx = self, .inspect = inspect });
        var cancel = os.Cancel{};
        if (self.script.mode == .idle) {
            _ = try runtime.refresh(.openai, &cancel);
            return "idle";
        }
        if (self.script.mode == .cancelled) cancel.stop();
        const provider: auth.Provider = if (self.script.mode == .mismatch) .google else .openai;
        const attempts: usize = if (self.script.twice) 2 else 1;
        for (0..attempts) |_| switch (runtime.loginWith(provider, entry.flow(), &cancel)) {
            .not_started, .not_committed => |err| return @errorName(err),
            .synchronized => {},
            else => return error.UnexpectedReceipt,
        };
        return "ok";
    }
};
// Let the parent queue a manual line after poll has already selected a client alone.
pub fn loginPeerReady(ctx: *anyopaque) !void {
    const host = Host.from(ctx);
    if (!host.script.hold_peer) return;
    host.script.hold_peer = false;
    try os.write(host.fd, "callback-ready\n");
    try ack(host.fd);
}
fn ready(fd: c_int, ms: c_int) !bool {
    var fds = [_]c.pollfd{.{ .fd = fd, .events = c.POLL.IN, .revents = 0 }};
    const n = c.poll(&fds, 1, ms);
    if (n < 0 and c.errno(n) != .INTR) return error.WaitFailed;
    return n > 0;
}
fn ack(fd: c_int) !void {
    var byte: [1]u8 = undefined;
    if (!try ready(fd, 5000) or c.read(fd, &byte, 1) != 1 or byte[0] != '!') return error.TestPeerGone;
}
fn run(init: std.process.Init.Minimal) !void {
    var pool = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const args = try init.args.toSlice(a);
    if (args.len != 2 or args[1].len > 4096) return error.BadArgument;
    const fd = if (c.getenv("RHO_TEST_LOGIN_FD")) |v| try std.fmt.parseInt(c_int, std.mem.span(v), 10) else -1;
    var host = Host{ .script = try std.json.parseFromSliceLeaky(Script, a, args[1], .{}), .fd = fd };
    const result = try host.run();
    const tty = @import("platform/tty.zig");
    if (tty.interrupted.load(.acquire) or tty.pause_requested.load(.acquire) or os.terminal_owned.load(.acquire)) return error.StalePrompt;
    const report = try @import("protocol/wire.zig").encode(a, .{ .result = result, .loads = host.loads, .starts = host.starts, .exchanges = host.exchanges, .writes = host.writes, .received = host.received, .polls = host.polls[0..host.count] });
    const out = if (fd >= 3) fd else 1;
    try os.writeWith(out, report, null);
    try os.writeWith(out, "\n", null);
    // Keep the process alive while the parent verifies restored termios and closed sockets.
    if (fd >= 3) try ack(fd);
}
pub fn main(init: std.process.Init.Minimal) u8 {
    os.installSignals();
    run(init) catch return 1;
    return 0;
}
