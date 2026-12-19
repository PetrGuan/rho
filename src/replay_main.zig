const std = @import("std");

/// Test-only handoff barrier: no wall-clock guess about when the worker finished syncing.
pub fn checkpointSynced() void {
    const raw = std.c.getenv("RHO_TEST_CHECKPOINT_FD") orelse return;
    const fd = std.fmt.parseInt(c_int, std.mem.span(raw), 10) catch return;
    if (std.c.write(fd, "!", 1) != 1) return;
    var fds = [_]std.c.pollfd{.{ .fd = fd, .events = std.c.POLL.IN, .revents = 0 }};
    if (std.c.poll(&fds, 1, 5000) > 0) {
        var byte: [1]u8 = undefined;
        _ = std.c.read(fd, &byte, 1);
    }
}

pub fn main(init: std.process.Init.Minimal) u8 {
    return @import("main.zig").start(init, true);
}
