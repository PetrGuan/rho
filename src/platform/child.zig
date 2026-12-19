//! macOS subprocesses. Shell exit and inherited pipe lifetime are separate observations.
// Pi utils/{child-process,shell}.ts and core/tools/bash.ts (MIT, Earendil Inc.).
const std = @import("std");
const c = std.c;
const sys = @import("system");
const os = @import("../platform.zig");
const Allocator = std.mem.Allocator;
const Argv = [*:null]const ?[*:0]const u8;
pub var test_spawns: std.atomic.Value(usize) = .init(0);

pub const Result = struct {
    reason: enum { exited, aborted, timeout, inherited },
    exit_code: u8,
    elapsed_ms: i64,
    exited_after_ms: ?i64,
    output_closed: bool,
    cleanup_unknown: bool,
};

pub const Spec = struct {
    dir: c_int,
    argv: Argv,
    timeout_ms: ?i64 = null,
    search: bool = false,
    input: ?c_int = null,
    inherit: []const c_int = &.{},
};

fn spawn(a: Allocator, spec: Spec, writer: c_int, cancel: *const os.Cancel) !c.pid_t {
    // No provider credentials, startup hooks (BASH_ENV), or protocol/test descriptors.
    const names = [_][:0]const u8{ "PATH", "HOME", "TMPDIR", "USER", "LOGNAME", "LANG", "LC_ALL", "LC_CTYPE", "TERM" };
    var env: [names.len:null]?[*:0]const u8 = @splat(null);
    var count: usize = 0;
    if (spec.search) {
        env[0] = "HOME=/var/empty";
        env[1] = "LANG=en_US.UTF-8";
    } else for (names) |name| {
        const val = c.getenv(name) orelse continue;
        env[count] = (try a.printSentinel("{s}={s}", .{ name, std.mem.span(val) }, 0)).ptr;
        count += 1;
    }
    var actions: c.posix_spawn_file_actions_t = undefined;
    if (c.posix_spawn_file_actions_init(&actions) != 0) return error.SpawnSetupFailed;
    defer _ = c.posix_spawn_file_actions_destroy(&actions);
    if (sys.posix_spawn_file_actions_addfchdir(@ptrCast(&actions), spec.dir) != 0) return error.SpawnSetupFailed;
    if (spec.input) |fd| {
        if (c.posix_spawn_file_actions_adddup2(&actions, fd, 0) != 0) return error.SpawnSetupFailed;
    } else if (c.posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", sys.O_RDONLY, 0) != 0) return error.SpawnSetupFailed;
    if (c.posix_spawn_file_actions_adddup2(&actions, writer, 1) != 0) return error.SpawnSetupFailed;
    // Shell streams share one pipe. Diagnostics must never become search protocol records.
    if (spec.search) {
        if (c.posix_spawn_file_actions_addopen(&actions, 2, "/dev/null", sys.O_WRONLY, 0) != 0) return error.SpawnSetupFailed;
        for (spec.inherit) |fd| {
            if (fd < 3 or c.posix_spawn_file_actions_addinherit_np(&actions, fd) != 0) return error.SpawnSetupFailed;
        }
    } else if (c.posix_spawn_file_actions_adddup2(&actions, writer, 2) != 0) return error.SpawnSetupFailed;
    var attr: c.posix_spawnattr_t = undefined;
    if (c.posix_spawnattr_init(&attr) != 0) return error.SpawnSetupFailed;
    defer _ = c.posix_spawnattr_destroy(&attr);
    var defaults = std.posix.sigemptyset();
    const mask = std.posix.sigemptyset();
    for ([_]c.SIG{ .PIPE, .INT, .TERM, .HUP, .QUIT, .CHLD }) |sig| std.posix.sigaddset(&defaults, sig);
    if (sys.posix_spawnattr_setsigdefault(@ptrCast(&attr), &defaults) != 0 or
        sys.posix_spawnattr_setsigmask(@ptrCast(&attr), &mask) != 0 or
        c.posix_spawnattr_setflags(&attr, .{ .SETSID = true, .CLOEXEC_DEFAULT = true, .SETSIGMASK = true, .SETSIGDEF = true }) != 0) return error.SpawnSetupFailed;
    try cancel.check();
    var pid: c.pid_t = undefined;
    if (@import("builtin").is_test) _ = test_spawns.fetchAdd(1, .monotonic);
    if (c.posix_spawn(&pid, spec.argv[0].?, &actions, &attr, spec.argv, &env) != 0) return error.SpawnFailed;
    return pid;
}

fn now() !i64 {
    const ms = os.nowMs(.MONOTONIC);
    return if (ms > 0) ms else error.ClockUnavailable;
}

const Child = struct {
    pid: c.pid_t,
    pipe: c_int,
    start: i64,
    exited: ?i64 = null,
    closed: bool = false,
    waitable: bool = true,
    signal_failed: bool = false,

    fn observe(self: *Child) !void {
        if (self.exited != null) return;
        // Keep the leader waitable, so its PID cannot be reused while we signal the group.
        var info: sys.siginfo_t = .{};
        if (sys.waitid(sys.P_PID, @intCast(self.pid), &info, sys.WEXITED | sys.WNOHANG | sys.WNOWAIT) != 0) {
            switch (c.errno(-1)) {
                .INTR => return,
                .CHILD => self.waitable = false,
                else => {},
            }
            return error.ProcessOutcomeUnknown;
        }
        if (info.si_pid == self.pid) self.exited = try now();
    }

    fn drain(self: *Child, capture: anytype, discard: bool) !bool {
        var buf: [16384]u8 = undefined;
        const n = c.read(self.pipe, &buf, buf.len);
        if (n < 0) return switch (c.errno(n)) {
            .INTR, .AGAIN => false,
            else => error.CommandReadFailed,
        };
        if (n == 0) {
            self.closed = true;
            return false;
        }
        if (!discard) try capture.push(buf[0..@intCast(n)]);
        return true;
    }

    fn watch(self: *Child, timeout_ms: ?i64, cancel: *const os.Cancel, capture: anytype) !@FieldType(Result, "reason") {
        var activity = self.start;
        var fresh_eof = false;
        while (true) {
            try self.observe();
            const time = try now();
            if (cancel.stopped()) return .aborted;
            if (self.closed and self.exited != null) return .exited;
            // The pipe often reaches EOF just before the child becomes waitable.
            var delay: i64 = if (fresh_eof) 1 else 25;
            fresh_eof = false;
            if (timeout_ms) |ms| {
                const remaining = ms - (time - self.start);
                if (remaining <= 0) return .timeout;
                delay = @min(delay, remaining);
            }
            if (self.exited) |exit| {
                // Continuous writes can postpone the idle deadline, but never forever.
                var grace = 100 - (time - @max(exit, activity));
                if (timeout_ms == null) grace = @min(grace, 2000 - (time - exit));
                if (grace <= 0) return .inherited;
                delay = @min(delay, grace);
            }
            var p = [_]c.pollfd{.{ .fd = if (self.closed) -1 else self.pipe, .events = c.POLL.IN, .revents = 0 }};
            const n = c.poll(&p, 1, @intCast(delay));
            if (n < 0 and c.errno(n) != .INTR) return error.CommandPollFailed;
            if (n > 0) {
                if (try self.drain(capture, false)) activity = try now();
                fresh_eof = self.closed;
            }
        }
    }

    fn reap(self: *Child) !u8 {
        if (!self.waitable or self.pid <= 1) return error.ProcessOutcomeUnknown;
        if (self.exited == null or !self.closed) {
            // Stop the group before killing it: a woken shell must not start the next command.
            _ = c.kill(-self.pid, .STOP);
            const killed = c.kill(-self.pid, .KILL);
            self.signal_failed = killed != 0 and c.errno(killed) != .SRCH;
            if (killed != 0 and self.exited == null) _ = c.kill(self.pid, .KILL);
        }
        for (0..100) |_| {
            var status: c_int = 0;
            const got = c.waitpid(self.pid, &status, c.W.NOHANG);
            if (got == self.pid) {
                const bits: u32 = @bitCast(status);
                if (c.W.IFEXITED(bits)) return @truncate(bits >> 8);
                if (c.W.IFSIGNALED(bits)) return @intCast(128 + (bits & 0x7f));
                return error.ProcessOutcomeUnknown;
            }
            if (got < 0 and c.errno(got) != .INTR) return error.ProcessOutcomeUnknown;
            var empty: [0]c.pollfd = .{};
            _ = c.poll(&empty, 0, 10);
        }
        return error.ProcessOutcomeUnknown;
    }
};

pub fn run(a: Allocator, spec: Spec, cancel: *const os.Cancel, capture: anytype) !Result {
    try cancel.check();
    const start = try now();
    var fds: [2]c_int = undefined;
    if (c.pipe(&fds) != 0) return error.PipeFailed;
    defer _ = c.close(fds[0]);
    const pid = blk: {
        defer _ = c.close(fds[1]);
        if (fds[0] < 3 or fds[1] < 3 or c.fcntl(fds[0], sys.F_SETFL, @as(c_int, sys.O_NONBLOCK)) < 0) return error.PipeFailed;
        break :blk try spawn(a, spec, fds[1], cancel);
    };
    var child: Child = .{ .pid = pid, .pipe = fds[0], .start = start };
    const outcome = child.watch(spec.timeout_ms, cancel, capture);
    const code = try child.reap();
    const reason = outcome catch |err| if (@as(anyerror, err) == error.Aborted) @as(@FieldType(Result, "reason"), .aborted) else return err;
    // Drain what was already in the pipe, but do not wait forever on a detached process.
    const cleanup = try now();
    while (!child.closed) {
        const left = 250 - ((try now()) - cleanup);
        if (left <= 0) break;
        var p = [_]c.pollfd{.{ .fd = child.pipe, .events = c.POLL.IN, .revents = 0 }};
        const n = c.poll(&p, 1, @intCast(left));
        if (n < 0 and c.errno(n) == .INTR) continue;
        if (n <= 0) break;
        _ = child.drain(capture, spec.search and cancel.stopped()) catch |err| {
            if (@as(anyerror, err) == error.Aborted and spec.search) continue;
            break;
        };
    }
    return .{
        .reason = reason,
        .exit_code = code,
        .elapsed_ms = (try now()) - start,
        .exited_after_ms = if (child.exited) |end| end - start else null,
        .output_closed = child.closed,
        // Search workers are a single executable, not a shell with descendant groups.
        .cleanup_unknown = !child.closed or (child.signal_failed and !spec.search),
    };
}

test "cancelling a busy search drains leftover pipe bytes without parsing them" {
    const t = std.testing;
    const Sink = struct {
        cancel: os.Cancel = .{},
        chunks: usize = 0,
        pub fn push(self: *@This(), _: []const u8) !void {
            self.chunks += 1;
            self.cancel.stop();
            return error.Aborted;
        }
    };
    var root = t.tmpDir(.{});
    defer root.cleanup();
    var pool = std.heap.ArenaAllocator.init(t.allocator);
    defer pool.deinit();
    var sink: Sink = .{};
    const argv = [_:null]?[*:0]const u8{"/usr/bin/yes"};
    const result = try run(pool.allocator(), .{ .dir = root.dir.handle, .argv = &argv, .search = true, .timeout_ms = 1000 }, &sink.cancel, &sink);
    try t.expectEqual(1, sink.chunks);
    try t.expectEqual(.aborted, result.reason);
    try t.expect(result.output_closed and !result.cleanup_unknown);
}

test "pre-cancel and spawn failure never masquerade as an exit code" {
    const t = std.testing;
    const Sink = struct {
        pub fn push(_: *@This(), _: []const u8) !void {
            return error.UnexpectedOutput;
        }
    };
    var root = t.tmpDir(.{});
    defer root.cleanup();
    var pool = std.heap.ArenaAllocator.init(t.allocator);
    defer pool.deinit();
    var sink: Sink = .{};
    const argv = [_:null]?[*:0]const u8{"/no-such-rho-test-program"};
    var cancel: os.Cancel = .{};
    const spec: Spec = .{ .dir = root.dir.handle, .argv = &argv };
    try t.expectError(error.SpawnFailed, run(pool.allocator(), spec, &cancel, &sink));
    cancel.stop();
    try t.expectError(error.Aborted, run(pool.allocator(), spec, &cancel, &sink));
}
