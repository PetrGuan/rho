//! Temporary private state outside the checkout, including its .zig-cache/tmp.
const std = @import("std");
const t = std.testing;
const os = @import("../platform.zig");

pub fn directory() ![:0]u8 {
    var salt: [16]u8 = undefined;
    std.c.arc4random_buf(&salt, salt.len);
    const path = try t.allocator.printSentinel("/private/tmp/rho-state-{s}", .{std.fmt.bytesToHex(salt, .lower)}, 0);
    errdefer t.allocator.free(path);
    if (std.c.mkdir(path.ptr, 0o700) != 0) return error.CreateDirectoryFailed;
    return path;
}
pub fn cleanup(path: [:0]u8) void {
    defer t.allocator.free(path);
    std.Io.Dir.cwd().deleteTree(t.io, path) catch @panic("test store cleanup");
}
pub fn awaitReaders(store: anytype, count: usize) !void {
    const start = os.nowMs(.MONOTONIC);
    const r = &store.reader;
    r.gate.lock();
    defer r.gate.unlock();
    while (r.current == null or r.current.?.readers != count or r.current.?.done) {
        if (os.nowMs(.MONOTONIC) - start > 750) return error.ReaderTimeout;
        try r.gate.waitCancellable(&.{});
    }
}
