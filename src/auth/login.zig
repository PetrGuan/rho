//! Sign-in starts only inside Runtime.loginWith, after admission for this provider.
//! Pi ai/src/auth/{helpers,oauth/load,oauth/device-code}.ts (MIT, Earendil Inc.).
const std = @import("std");
const os = @import("../platform.zig");
const tty = @import("../platform/tty.zig");
const Clock = @import("../runtime.zig").Clock;
const auth = @import("store.zig");
const Login = @import("runtime.zig").Login;
pub const Redirect = @import("redirect.zig").Redirect;

/// One stable entry per owner and provider. The trusted host owns both callback contexts.
pub const Entry = struct {
    provider: auth.Provider,
    source: union(enum) {
        registered: Login,
        lazy: struct {
            ctx: *anyopaque,
            load: *const fn (*anyopaque, auth.Provider, *const os.Cancel) anyerror!Login,
        },
    },

    pub fn flow(self: *Entry) Login {
        return .{ .ctx = self, .acquire = acquire };
    }
    fn acquire(ctx: *anyopaque, id: auth.Provider, cancel: *const os.Cancel) !auth.Credential {
        const self: *Entry = @ptrCast(@alignCast(ctx));
        if (self.provider != id) return error.ProviderMismatch;
        try cancel.check();
        if (self.source == .lazy) {
            const loader = self.source.lazy;
            const registered = try loader.load(loader.ctx, id, cancel);
            try cancel.check();
            self.source = .{ .registered = registered };
        }
        try cancel.check();
        const adapter = self.source.registered;
        return adapter.acquire(adapter.ctx, id, cancel);
    }
};

/// Provider I/O must honor this same deadline and cancellation. No background exchanges.
pub const Window = struct {
    clock: Clock,
    cancel: *const os.Cancel,
    deadline: i64,
    terminal: ?c_int = null,

    pub fn start(clock: Clock, cancel: *const os.Cancel, lifetime_ms: u32) !Window {
        try cancel.check();
        if (lifetime_ms == 0) return error.LoginTimeout;
        return .{ .clock = clock, .cancel = cancel, .deadline = clock.now() +| lifetime_ms };
    }
    pub fn remaining(self: Window) !u32 {
        try self.cancel.check();
        if (self.terminal) |fd| if (!tty.connected(fd)) return error.Aborted;
        const left = self.deadline -| self.clock.now();
        if (left <= 0) return error.LoginTimeout;
        return @intCast(@min(left, std.math.maxInt(u32)));
    }
    pub fn wait(self: Window, ms: u32) !void {
        const until = self.clock.now() +| ms;
        while (true) {
            const left = try self.remaining();
            const delay = until -| self.clock.now();
            if (delay <= 0) return;
            const slice: u32 = @intCast(@min(delay, left, 50));
            if (self.terminal) |fd| {
                // Before the prompt opens, input (including raw Ctrl+C) can only cancel.
                var fds = [_]std.c.pollfd{.{ .fd = fd, .events = std.c.POLL.IN, .revents = 0 }};
                const n = std.c.poll(&fds, 1, @intCast(slice));
                if (n > 0) return error.Aborted;
                if (n < 0 and std.c.errno(n) != .INTR) return error.WaitFailed;
            } else try self.clock.sleep(self.clock.ctx, slice);
        }
    }
};

pub const Device = struct {
    ctx: *anyopaque,
    poll: *const fn (*anyopaque, Window) anyerror!Result,
    expires_ms: u32,
    interval_ms: ?u32 = null,
    wait_first: bool = true,

    pub const Result = union(enum) { pending, slow_down: ?u32, complete: auth.Credential };

    pub fn run(self: Device, clock: Clock, cancel: *const os.Cancel) !auth.Credential {
        const window = try Window.start(clock, cancel, self.expires_ms);
        var interval = @max(1000, self.interval_ms orelse 5000);
        if (self.wait_first) try window.wait(interval);
        while (true) {
            _ = try window.remaining();
            const result = try self.poll(self.ctx, window);
            _ = try window.remaining();
            switch (result) {
                .complete => |value| return value,
                .pending => {},
                .slow_down => |minimum| {
                    // RFC 8628 §3.5. Never shorten the existing floor on a slow_down.
                    interval = if (minimum != null and minimum.? > 0) @max(interval, minimum.?) else interval +| 5000;
                },
            }
            try window.wait(interval);
        }
    }
};

test "device login cannot publish an approval after cancellation or expiry" {
    const Fake = struct {
        now: i64 = 0,
        cancel: os.Cancel = .{},
        expire: bool,
        calls: usize = 0,
        fn get(ctx: ?*anyopaque) i64 {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            return self.now;
        }
        fn poll(ctx: *anyopaque, _: Window) !Device.Result {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.calls += 1;
            if (self.expire) self.now = 1000 else self.cancel.stop();
            return .{ .complete = .{ .api_key = "synthetic" } };
        }
    };
    for ([_]bool{ true, false }) |expire| {
        var fake = Fake{ .expire = expire };
        const device = Device{ .ctx = &fake, .poll = Fake.poll, .wait_first = false, .expires_ms = 1000 };
        try std.testing.expectError(if (expire) error.LoginTimeout else error.Aborted, device.run(.{ .ctx = &fake, .get = Fake.get }, &fake.cancel));
        try std.testing.expectEqual(1, fake.calls);
    }
}
