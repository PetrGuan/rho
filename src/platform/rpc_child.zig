//! A directly spawned macOS RPC peer. No shell, inherited environment, or process-wide signal changes.
const std = @import("std");
const c = std.c;
const Bytes = []const u8;
const Allocator = std.mem.Allocator;
extern "c" fn posix_spawnattr_setsigdefault(attr: *c.posix_spawnattr_t, set: *const c.sigset_t) c_int;
extern "c" fn posix_spawnattr_setsigmask(attr: *c.posix_spawnattr_t, set: *const c.sigset_t) c_int;

pub const Options = struct {
    executable: Bytes,
    cwd: Bytes,
    args: []const Bytes = &.{},
    /// Exact NAME=value strings. No ambient provider keys or terminal tokens.
    environment: []const Bytes = &.{},
    /// Optional caller-owned file descriptor. The caller must drain it if it is a pipe.
    stderr: ?c_int = null,
};
pub const Exit = union(enum) { code: u8, signal: u8 };

pub fn now() !i64 {
    var t: c.timespec = undefined;
    if (c.clock_gettime(.MONOTONIC, &t) != 0) return error.ClockUnavailable;
    return @as(i64, t.sec) * 1000 + @divTrunc(t.nsec, 1000000);
}

fn pipe() ![2]c_int {
    var pair: [2]c_int = undefined;
    if (c.pipe(&pair) != 0) return error.PipeFailed;
    errdefer for (pair) |fd| {
        _ = c.close(fd);
    };
    for (pair) |fd| {
        if (fd < 3 or c.fcntl(fd, c.F.SETFD, @as(c_int, 1)) < 0) return error.PipeFailed;
    }
    return pair;
}
fn nonblocking(fd: c_int) !void {
    const flags = c.fcntl(fd, c.F.GETFL);
    const nonblock: c_int = @bitCast(c.O{ .NONBLOCK = true });
    if (flags < 0 or c.fcntl(fd, c.F.SETFL, flags | nonblock) < 0) return error.PipeFailed;
}
fn z(a: Allocator, arg: Bytes) ![*:0]const u8 {
    if (std.mem.findScalar(u8, arg, 0) != null) return error.BadArgument;
    return (try a.dupeSentinel(u8, arg, 0)).ptr;
}

pub const Child = struct {
    pid: c.pid_t,
    input: c_int,
    output: c_int,
    status: ?Exit = null,
    lost: bool = false,

    pub fn spawn(gpa: Allocator, options: Options) !Child {
        if (!std.fs.path.isAbsolute(options.executable) or !std.fs.path.isAbsolute(options.cwd)) return error.AbsolutePathRequired;
        var chld: c.Sigaction = undefined;
        std.posix.sigaction(.CHLD, null, &chld);
        if (chld.handler.handler == c.SIG.IGN or chld.flags & c.SA.NOCLDWAIT != 0) return error.ChildNotWaitable;
        var pool = std.heap.ArenaAllocator.init(gpa);
        defer pool.deinit();
        const a = pool.allocator();
        const argv = try a.allocSentinel(?[*:0]const u8, options.args.len + 3, null);
        argv[0] = try z(a, options.executable);
        argv[1] = "--mode";
        argv[2] = "rpc";
        for (argv[3..], options.args) |*ptr, arg| ptr.* = try z(a, arg);
        const env = try a.allocSentinel(?[*:0]const u8, options.environment.len, null);
        for (env, options.environment) |*ptr, arg| {
            const pair = std.mem.cutScalar(u8, arg, '=') orelse return error.InvalidEnvironment;
            if (pair[0].len == 0 or std.mem.eql(u8, pair[0], "OSC7577_TOKEN")) return error.InvalidEnvironment;
            ptr.* = try z(a, arg);
        }
        if (options.stderr) |fd| if (fd < 2 or c.fcntl(fd, c.F.GETFD) < 0) return error.InvalidDescriptor;
        const tx = try pipe();
        defer _ = c.close(tx[0]);
        errdefer _ = c.close(tx[1]);
        const rx = try pipe();
        defer _ = c.close(rx[1]);
        errdefer _ = c.close(rx[0]);
        try nonblocking(tx[1]);
        try nonblocking(rx[0]);
        // A broken agent stdin must not terminate an embedding host.
        if (c.fcntl(tx[1], c.F.SETNOSIGPIPE, @as(c_int, 1)) < 0) return error.PipeFailed;
        var actions: c.posix_spawn_file_actions_t = undefined;
        if (c.posix_spawn_file_actions_init(&actions) != 0) return error.SpawnSetupFailed;
        defer _ = c.posix_spawn_file_actions_destroy(&actions);
        if (c.posix_spawn_file_actions_addchdir_np(&actions, try z(a, options.cwd)) != 0 or
            c.posix_spawn_file_actions_adddup2(&actions, tx[0], 0) != 0 or
            c.posix_spawn_file_actions_adddup2(&actions, rx[1], 1) != 0) return error.SpawnSetupFailed;
        if (options.stderr) |fd| {
            const rc = if (fd == 2) c.posix_spawn_file_actions_addinherit_np(&actions, 2) else c.posix_spawn_file_actions_adddup2(&actions, fd, 2);
            if (rc != 0) return error.SpawnSetupFailed;
        } else if (c.posix_spawn_file_actions_addopen(&actions, 2, "/dev/null", @bitCast(c.O{ .ACCMODE = .WRONLY }), 0) != 0) return error.SpawnSetupFailed;
        var attr: c.posix_spawnattr_t = undefined;
        if (c.posix_spawnattr_init(&attr) != 0) return error.SpawnSetupFailed;
        defer _ = c.posix_spawnattr_destroy(&attr);
        var defaults = std.posix.sigemptyset();
        const mask = std.posix.sigemptyset();
        for ([_]c.SIG{ .INT, .TERM, .PIPE, .CHLD, .HUP, .QUIT }) |sig| std.posix.sigaddset(&defaults, sig);
        if (posix_spawnattr_setsigdefault(&attr, &defaults) != 0 or posix_spawnattr_setsigmask(&attr, &mask) != 0 or
            c.posix_spawnattr_setflags(&attr, .{ .CLOEXEC_DEFAULT = true, .SETSID = true, .SETSIGMASK = true, .SETSIGDEF = true }) != 0) return error.SpawnSetupFailed;
        var pid: c.pid_t = undefined;
        if (c.posix_spawn(&pid, argv[0].?, &actions, &attr, argv.ptr, env.ptr) != 0) return error.SpawnFailed;
        return .{ .pid = pid, .input = tx[1], .output = rx[0] };
    }
    pub fn closeInput(self: *Child) void {
        if (self.input >= 0) _ = c.close(self.input);
        self.input = -1;
    }
    pub fn closeOutput(self: *Child) void {
        if (self.output >= 0) _ = c.close(self.output);
        self.output = -1;
    }
    /// This client must be the sole reaper. Never signal the PID after losing ownership.
    pub fn observe(self: *Child) !bool {
        if (self.lost) return error.ProcessOutcomeUnknown;
        if (self.status != null) return true;
        var status: c_int = 0;
        const got = c.waitpid(self.pid, &status, c.W.NOHANG);
        if (got == 0 or (got < 0 and c.errno(got) == .INTR)) return false;
        const bits: u32 = @bitCast(status);
        if (got != self.pid or (!c.W.IFEXITED(bits) and !c.W.IFSIGNALED(bits))) {
            self.lost = true;
            return error.ProcessOutcomeUnknown;
        }
        self.status = if (c.W.IFEXITED(bits)) .{ .code = @truncate(bits >> 8) } else .{ .signal = @intCast(bits & 0x7f) };
        return true;
    }
    pub fn stop(self: *Child) !Exit {
        self.closeInput();
        defer self.closeOutput();
        var buf: [16384]u8 = undefined;
        // EOF lets the agent finish a committed tool batch. Drain replies even during shutdown.
        for ([_]?c.SIG{ null, .TERM, .KILL }) |sig| {
            if (try self.observe()) return self.status.?;
            if (sig) |s| _ = c.kill(self.pid, s);
            const until = try now() + 1000;
            while (try now() < until) {
                if (try self.observe()) return self.status.?;
                var fds = [_]c.pollfd{.{ .fd = self.output, .events = c.POLL.IN, .revents = 0 }};
                if (c.poll(&fds, 1, 10) > 0) {
                    const n = c.read(self.output, &buf, buf.len);
                    if (n == 0 or (n < 0 and c.errno(n) != .INTR and c.errno(n) != .AGAIN)) self.closeOutput();
                }
            }
        }
        if (try self.observe()) return self.status.?;
        return error.ProcessOutcomeUnknown;
    }
};
