//! A blocked inherited pipe must not make the command hang or change another writer's flags.
const std = @import("std");
const c = std.c;
const os = @import("../platform.zig");
const Gate = @import("../runtime.zig").Gate;
const Bytes = []const u8;

const Job = struct {
    fd: c_int,
    parts: []const Bytes,
    cancel: ?*const os.Cancel,
    gate: Gate = .{},
    done: bool = false,
    result: anyerror!void = undefined,
    progress: std.atomic.Value(i64),

    // Deferred pthread cancellation is safe here only: no owned resources or locks
    // across the cancellation points (write and poll). The caller always joins.
    fn drain(self: *Job) !void {
        for (self.parts) |part| {
            var rest = part;
            while (rest.len != 0) {
                if (self.cancel) |token| try token.check();
                const n = c.write(self.fd, rest.ptr, @min(rest.len, @import("system").PIPE_BUF));
                if (n > 0) {
                    rest = rest[@intCast(n)..];
                    if (self.cancel != null) self.progress.store(os.nowMs(.MONOTONIC), .release);
                    continue;
                }
                if (n == 0) return error.WriteFailed;
                switch (c.errno(n)) {
                    .INTR => continue,
                    .AGAIN => {
                        var fds = [_]c.pollfd{.{ .fd = self.fd, .events = c.POLL.OUT, .revents = 0 }};
                        const ready = c.poll(&fds, 1, 50);
                        if (ready < 0 and c.errno(ready) != .INTR) return error.WriteFailed;
                    },
                    else => return error.WriteFailed,
                }
            }
        }
    }
    fn run(ctx: ?*anyopaque) callconv(.c) ?*anyopaque {
        const job: *Job = @ptrCast(@alignCast(ctx.?));
        const result = job.drain();
        job.gate.lock();
        job.result = result;
        job.done = true;
        job.gate.wake();
        job.gate.unlock();
        return null;
    }
};

pub fn send(fd: c_int, parts: []const Bytes, budget: i64) !void {
    return sendWith(fd, parts, budget, &.{});
}

/// A first termination signal must not suppress a commit receipt. Bound the entire diagnostic.
pub fn finalError(text: Bytes) void {
    sendWith(2, &.{text}, 200, null) catch {};
}

fn sendWith(fd: c_int, parts: []const Bytes, budget: i64, cancel: ?*const os.Cancel) !void {
    if (cancel) |token| try token.check();
    var job = Job{ .fd = fd, .parts = parts, .cancel = cancel, .progress = .init(os.nowMs(.MONOTONIC)) };
    defer job.gate.deinit();
    var thread: c.pthread_t = undefined;
    if (c.pthread_create(&thread, null, Job.run, &job) != .SUCCESS) return error.WriteFailed;
    defer if (c.pthread_join(thread, null) != .SUCCESS) @panic("listing writer join");
    job.gate.lock();
    defer job.gate.unlock();
    errdefer if (!job.done) {
        _ = c.pthread_cancel(thread);
    };
    while (!job.done) {
        if (os.nowMs(.MONOTONIC) -| job.progress.load(.acquire) >= budget) return error.OutputStalled;
        try job.gate.waitCancellable(cancel);
    }
    return job.result;
}
