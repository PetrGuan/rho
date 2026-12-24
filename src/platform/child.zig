//! macOS subprocesses. Shell exit and inherited pipe lifetime are separate observations.
// Pi utils/{child-process,shell}.ts and core/tools/bash.ts (MIT, Earendil Inc.).
const std = @import("std");
const c = std.c;
const sys = @import("system");
const os = @import("../platform.zig");
const lifetime = @import("process_lifetime.zig");
const Allocator = std.mem.Allocator;
const Argv = [*:null]const ?[*:0]const u8;
pub var test_spawns: std.atomic.Value(usize) = .init(0);

pub const Result = struct {
    reason: lifetime.Reason,
    exit_code: u8,
    elapsed_ms: i64,
    exited_after_ms: ?i64,
    output_closed_after_ms: ?i64,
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
    state: lifetime.Lifetime = .{},
    waitable: bool = true,
    signal_failed: bool = false,

    fn observe(self: *Child) !void {
        if (self.state.exit_ms != null) return;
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
        if (info.si_pid == self.pid) self.state.exit_ms = (try now()) - self.start;
    }

    fn drain(self: *Child, capture: anytype, discard: bool) !bool {
        var buf: [16384]u8 = undefined;
        const n = c.read(self.pipe, &buf, buf.len);
        if (n < 0) return switch (c.errno(n)) {
            .INTR, .AGAIN => false,
            else => error.CommandReadFailed,
        };
        if (n == 0) {
            self.state.eof_ms = (try now()) - self.start;
            return false;
        }
        if (!discard) try capture.push(buf[0..@intCast(n)]);
        return true;
    }

    fn watch(self: *Child, timeout_ms: ?i64, cancel: *const os.Cancel, capture: anytype) !@FieldType(Result, "reason") {
        var deadline = timeout_ms;
        var fresh_eof = false;
        while (true) {
            try self.observe();
            if (@import("builtin").is_test and @TypeOf(capture) == *lifetime.ExitProbe) {
                if (self.state.exit_ms != null and self.state.eof_ms == null and capture.observations == 0) {
                    var byte: [1]u8 = undefined;
                    const read = c.read(self.pipe, &byte, byte.len);
                    if (read < 0) switch (c.errno(read)) {
                        .INTR => continue,
                        .AGAIN => capture.arm(self.state.exit_ms.?, &deadline),
                        else => return error.CommandReadFailed,
                    } else if (read == 0) {
                        self.state.eof_ms = (try now()) - self.start;
                    } else return error.UnexpectedOutput;
                }
            }
            const delay = switch (self.state.decide((try now()) - self.start, deadline, cancel.stopped())) {
                .finish => |reason| return reason,
                .wait => |ms| if (fresh_eof) 1 else ms,
            };
            // The pipe often reaches EOF just before the child becomes waitable.
            fresh_eof = false;
            var p = [_]c.pollfd{.{ .fd = if (self.state.eof_ms != null) -1 else self.pipe, .events = c.POLL.IN, .revents = 0 }};
            const n = c.poll(&p, 1, @intCast(delay));
            if (n < 0 and c.errno(n) != .INTR) return error.CommandPollFailed;
            if (n > 0) {
                if (try self.drain(capture, false)) self.state.activity_ms = (try now()) - self.start;
                fresh_eof = self.state.eof_ms != null;
            }
        }
    }

    fn reap(self: *Child) !u8 {
        if (!self.waitable or self.pid <= 1) return error.ProcessOutcomeUnknown;
        if (self.state.exit_ms == null or self.state.eof_ms == null) {
            // Stop the group before killing it: a woken shell must not start the next command.
            _ = c.kill(-self.pid, .STOP);
            const killed = c.kill(-self.pid, .KILL);
            self.signal_failed = killed != 0 and c.errno(killed) != .SRCH;
            if (killed != 0 and self.state.exit_ms == null) _ = c.kill(self.pid, .KILL);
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
    var failure: ?anyerror = null;
    const reason = outcome catch |err| blk: {
        if (@as(anyerror, err) != error.Aborted) failure = err;
        break :blk lifetime.Reason.aborted;
    };
    // Drain what was already in the pipe, but do not wait forever on a detached process.
    const cleanup = now() catch return error.ProcessOutcomeUnknown;
    while (child.state.eof_ms == null) {
        const left = 250 - ((now() catch return error.ProcessOutcomeUnknown) - cleanup);
        if (left <= 0) break;
        var p = [_]c.pollfd{.{ .fd = child.pipe, .events = c.POLL.IN, .revents = 0 }};
        const n = c.poll(&p, 1, @intCast(left));
        if (n < 0 and c.errno(n) == .INTR) continue;
        if (n <= 0) break;
        _ = child.drain(capture, failure != null or (spec.search and cancel.stopped())) catch |err| {
            if (@as(anyerror, err) == error.Aborted and spec.search) continue;
            if (failure != null) break;
            failure = err;
        };
    }
    const unknown = child.state.eof_ms == null or (child.signal_failed and !spec.search);
    if (failure) |err| return if (unknown) error.ProcessOutcomeUnknown else err;
    return .{
        .reason = reason,
        .exit_code = code,
        .elapsed_ms = (now() catch return error.ProcessOutcomeUnknown) - start,
        .exited_after_ms = child.state.exit_ms,
        .output_closed_after_ms = child.state.eof_ms,
        .output_closed = child.state.eof_ms != null,
        // Search workers are a single executable, not a shell with descendant groups.
        .cleanup_unknown = unknown,
    };
}

test "Bash stdout and stderr share the captured stream and preserve a nonzero exit" {
    const t = std.testing;
    var root = t.tmpDir(.{});
    defer root.cleanup();
    var pool = std.heap.ArenaAllocator.init(t.allocator);
    defer pool.deinit();
    var capture = @import("../tools/command_output.zig").Capture{ .a = pool.allocator() };
    defer capture.deinit();
    const argv = [_:null]?[*:0]const u8{ "/bin/bash", "--noprofile", "--norc", "-c", "printf out; printf err >&2; exit 7" };
    const result = try run(pool.allocator(), .{ .dir = root.dir.handle, .argv = &argv, .timeout_ms = 2500 }, &.{}, &capture);
    try capture.finish(result.output_closed);
    try t.expect(result.reason == .exited and result.exit_code == 7);
    try t.expect(result.output_closed and !result.cleanup_unknown);
    try t.expectEqualStrings("outerr", capture.snapshot().content);
}

test "a shell exit does not close a descendant's writer" {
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
    const argv = [_:null]?[*:0]const u8{ "/bin/bash", "--noprofile", "--norc", "-c", "/bin/sleep 5 & exit 9" };
    const result = try run(pool.allocator(), .{ .dir = root.dir.handle, .argv = &argv, .timeout_ms = 2500 }, &.{}, &sink);
    try t.expectEqual(.inherited, result.reason);
    try t.expectEqual(9, result.exit_code);
    try t.expect(result.output_closed and !result.cleanup_unknown);
    try t.expect(result.output_closed_after_ms.? >= result.exited_after_ms.? + 100);
}

test "timeout and cancellation after Bash exits still close the inherited pipe" {
    const t = std.testing;
    var root = t.tmpDir(.{});
    defer root.cleanup();
    var argv = [_:null]?[*:0]const u8{ "/bin/bash", "--noprofile", "--norc", "-c", "exit 9" };
    {
        var pool = std.heap.ArenaAllocator.init(t.allocator);
        defer pool.deinit();
        var cancel: os.Cancel = .{};
        var probe = lifetime.ExitProbe{ .cancel = &cancel.requested };
        const result = try run(pool.allocator(), .{ .dir = root.dir.handle, .argv = &argv, .timeout_ms = 2500 }, &cancel, &probe);
        try t.expect(result.reason == .exited and result.exit_code == 9 and probe.observations == 0);
    }
    argv[4] = "/bin/sleep 5 & exit 9";
    for ([_]bool{ false, true }) |abort| {
        var pool = std.heap.ArenaAllocator.init(t.allocator);
        defer pool.deinit();
        var cancel: os.Cancel = .{};
        var probe = lifetime.ExitProbe{ .cancel = if (abort) &cancel.requested else null };
        const result = try run(pool.allocator(), .{ .dir = root.dir.handle, .argv = &argv, .timeout_ms = 2500 }, &cancel, &probe);
        try t.expect(result.output_closed and !result.cleanup_unknown);
        try probe.check(result.reason, result.exit_code, result.exited_after_ms, result.output_closed_after_ms);
    }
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
