//! A leader exit is not EOF. All times are monotonic milliseconds since launch.
const std = @import("std");

pub const Reason = enum { exited, aborted, timeout, inherited };
pub const Decision = union(enum) { wait: u32, finish: Reason };

pub const Lifetime = struct {
    exit_ms: ?i64 = null,
    eof_ms: ?i64 = null,
    activity_ms: i64 = 0,

    pub fn decide(self: Lifetime, elapsed: i64, timeout: ?i64, cancelled: bool) Decision {
        if (cancelled) return .{ .finish = .aborted };
        if (self.exit_ms != null and self.eof_ms != null) return .{ .finish = .exited };
        var delay: i64 = 25;
        if (timeout) |ms| {
            if (elapsed >= ms) return .{ .finish = .timeout };
            delay = @min(delay, ms - elapsed);
        }
        if (self.exit_ms) |exit| {
            var grace = 100 - (elapsed - @max(exit, self.activity_ms));
            if (timeout == null) grace = @min(grace, 2000 - (elapsed - exit));
            if (grace <= 0) return .{ .finish = .inherited };
            delay = @min(delay, grace);
        }
        return .{ .wait = @intCast(delay) };
    }
};

pub const ExitProbe = struct {
    cancel: ?*std.atomic.Value(bool),
    observations: usize = 0,
    unexpected_output: bool = false,

    /// Only after the OS confirms both leader exit and an empty pipe with a live writer.
    pub fn arm(self: *ExitProbe, elapsed: i64, deadline: *?i64) void {
        self.observations += 1;
        if (self.cancel) |flag| {
            flag.store(true, .release);
        } else {
            deadline.* = @min(deadline.*.?, elapsed + 40);
        }
    }
    pub fn push(self: *ExitProbe, _: []const u8) !void {
        self.unexpected_output = true;
    }
    pub fn check(self: ExitProbe, reason: Reason, code: u32, exit_ms: ?i64, eof_ms: ?i64) !void {
        const t = std.testing;
        try t.expectEqual(1, self.observations);
        try t.expect(!self.unexpected_output);
        try t.expectEqual(9, code);
        try t.expect(exit_ms != null and eof_ms != null);
        try t.expectEqual(if (self.cancel == null) Reason.timeout else Reason.aborted, reason);
        try t.expect(eof_ms.? >= exit_ms.? + @as(i64, if (self.cancel == null) 40 else 0));
    }
};

test "late data renews only idle grace, never the total deadline" {
    const t = std.testing;
    var state: Lifetime = .{ .exit_ms = 10, .activity_ms = 90 };
    try t.expectEqual(1, state.decide(189, null, false).wait);
    try t.expectEqual(.inherited, state.decide(190, null, false).finish);
    try t.expectEqual(.timeout, state.decide(180, 180, false).finish);
    state.activity_ms = 2009;
    try t.expectEqual(.inherited, state.decide(2010, null, false).finish);
    state.eof_ms = 2010;
    try t.expectEqual(.exited, state.decide(2010, null, false).finish);
    try t.expectEqual(.aborted, state.decide(2010, null, true).finish);
    state.exit_ms = null;
    try t.expectEqual(.timeout, state.decide(2011, 2011, false).finish);
}
