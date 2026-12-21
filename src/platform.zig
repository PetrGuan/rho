const std = @import("std");
const c = std.c;
const sys = @import("system");

// No allocator, I/O or application callbacks in the signal handler. Main owns cleanup.
var signal_status: std.atomic.Value(u8) = .init(0);
pub var live_children: std.atomic.Value(u32) = .init(0);
var forced: std.atomic.Value(u8) = .init(0);
// Repeated termination must leave the owner a chance to restore raw mode before _exit.
pub var terminal_owned: std.atomic.Value(bool) = .init(false);

pub fn childFinished() void {
    if (live_children.fetchSub(1, .seq_cst) != 1) return;
    const status = forced.load(.seq_cst);
    if (status != 0 and !terminal_owned.load(.seq_cst)) c._exit(status);
}

fn interrupt(sig: c.SIG) callconv(.c) void {
    if (sig == .ALRM) {
        const pending = forced.load(.seq_cst);
        c._exit(if (pending == 0) 142 else pending);
    }
    const status: u8 = switch (sig) {
        .HUP => 129,
        .TERM => 143,
        else => 1,
    };
    // A repeated signal must not strand a detached child in the middle of group cleanup.
    if (signal_status.swap(status, .acq_rel) != 0) {
        if (forced.swap(status, .seq_cst) == 0) _ = sys.alarm(3);
        if (live_children.load(.seq_cst) == 0 and !terminal_owned.load(.seq_cst)) c._exit(status);
    }
}

pub fn installSignals() void {
    const action: c.Sigaction = .{ .handler = .{ .handler = interrupt }, .mask = std.posix.sigemptyset(), .flags = 0 };
    for ([_]c.SIG{ .INT, .HUP, .TERM, .ALRM }) |sig| std.posix.sigaction(sig, &action, null);
    // An inherited SIG_IGN for SIGCHLD would release the PID before we can observe exit.
    std.posix.sigaction(.CHLD, &.{ .handler = .{ .handler = c.SIG.DFL }, .mask = std.posix.sigemptyset(), .flags = 0 }, null);
    std.posix.sigaction(.PIPE, &.{ .handler = .{ .handler = c.SIG.IGN }, .mask = std.posix.sigemptyset(), .flags = 0 }, null);
}

pub fn signalStatus() u8 {
    return signal_status.load(.monotonic);
}

pub const Cancel = struct {
    requested: std.atomic.Value(bool) = .init(false),

    pub fn stop(self: *Cancel) void {
        self.requested.store(true, .release);
    }
    pub fn stopped(self: *const Cancel) bool {
        return signalStatus() != 0 or self.requested.load(.acquire);
    }
    pub fn check(self: *const Cancel) !void {
        if (self.stopped()) return error.Aborted;
    }
};

pub fn nowMs(clock: c.clockid_t) i64 {
    var t: c.timespec = undefined;
    if (c.clock_gettime(clock, &t) != 0) return 0;
    return @as(i64, t.sec) * 1000 + @divTrunc(t.nsec, 1_000_000);
}

pub fn timestamp(buf: *[32]u8) ![]const u8 {
    return timestampMs(buf, nowMs(.REALTIME));
}

pub fn timestampMs(buf: *[32]u8, value: i64) ![]const u8 {
    if (value < 0 or value > 253402300799999) return error.InvalidTimestamp;
    const ms: u64 = @intCast(value);
    const instant: std.time.epoch.EpochSeconds = .{ .secs = ms / 1000 };
    const date = instant.getEpochDay().calculateYearDay();
    const day = date.calculateMonthDay();
    const seconds = instant.getDaySeconds();
    return std.fmt.bufPrint(buf, "{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}.{d:0>3}Z", .{
        date.year, day.month.numeric(), day.day_index + 1, seconds.getHoursIntoDay(), seconds.getMinutesIntoHour(), seconds.getSecondsIntoMinute(), ms % 1000,
    });
}

/// Inverse of timestampMs for Pi/Rho UTC timestamps. timegm normalizes invalid dates.
pub fn parseTimestamp(text: []const u8) !i64 {
    if (text.len != 24) return error.InvalidTimestamp;
    var tm: sys.struct_tm = .{};
    var z: [24:0]u8 = undefined;
    @memcpy(&z, text);
    if (sys.strptime(&z, "%Y-%m-%dT%H:%M:%S.", &tm) == null) return error.InvalidTimestamp;
    const millis = std.fmt.parseInt(u16, text[20..23], 10) catch return error.InvalidTimestamp;
    if (tm.tm_year < 70 or tm.tm_year > 8099) return error.InvalidTimestamp;
    const value = sys.timegm(&tm) * 1000 + millis;
    var buf: [32]u8 = undefined;
    if (!std.mem.eql(u8, try timestampMs(&buf, value), text)) return error.InvalidTimestamp;
    return value;
}

test "UTC session timestamps reject normalized dates" {
    const t = std.testing;
    var buf: [32]u8 = undefined;
    for ([_]i64{ 0, 1, 946684800000, 1709164800123, 253402300799999 }) |ms| try t.expectEqual(ms, try parseTimestamp(try timestampMs(&buf, ms)));
    try t.expectError(error.InvalidTimestamp, parseTimestamp("2025-02-29T00:00:00.000Z"));
}

pub fn cwd(buf: *[std.posix.PATH_MAX]u8) ![]const u8 {
    const path = c.getcwd(buf, buf.len) orelse return error.WorkingDirectoryUnavailable;
    return std.mem.sliceTo(path[0..buf.len], 0);
}

// Lookup of a known child requires directory search, not permission to list names.
pub const search_dir: c.O = @bitCast(@as(u32, sys.O_SEARCH | sys.O_CLOEXEC | sys.O_NOFOLLOW));

fn enforcesOwnership(flags: u32) bool {
    return flags & sys.MNT_LOCAL != 0 and flags & (sys.MNT_IGNORE_OWNERSHIP | sys.MNT_RDONLY) == 0;
}

test "writes need a local mount enforcing ownership" {
    try std.testing.expect(enforcesOwnership(sys.MNT_LOCAL));
    try std.testing.expect(!enforcesOwnership(sys.MNT_LOCAL | sys.MNT_IGNORE_OWNERSHIP));
    try std.testing.expect(!enforcesOwnership(0));
    try std.testing.expectError(error.StatFailed, requireOwnedVolume(-1));
}

pub fn requireOwnedVolume(fd: c_int) !void {
    var volume: sys.struct_statfs = undefined;
    if (sys.fstatfs(fd, &volume) != 0) return error.StatFailed;
    if (!enforcesOwnership(volume.f_flags)) return error.UnsupportedWriteVolume;
}

pub fn requireNoAcl(fd: c_int) !void {
    if (sys.acl_get_fd_np(fd, sys.ACL_TYPE_EXTENDED)) |acl| {
        _ = sys.acl_free(acl);
        return error.DirectoryAclUnsupported;
    }
    // Darwin returns ENOENT for an open descriptor with no extended ACL.
    if (c.errno(-1) != .NOENT) return error.DirectoryAclUnavailable;
}

/// Staging changes where ACLs would be inherited, and cleanup needs exclusive control
/// of directory entries. Do not strip a user's ACL or try to infer it from mode bits.
pub fn requireWriteDirectory(fd: c_int) !c.Stat {
    try requireOwnedVolume(fd);
    var info: c.Stat = undefined;
    if (c.fstat(fd, &info) != 0) return error.StatFailed;
    if (!c.S.ISDIR(info.mode) or info.uid != c.geteuid() or info.mode & 0o022 != 0) return error.SharedWriteDirectory;
    if (info.mode & 0o300 != 0o300 or info.flags & (sys.UF_IMMUTABLE | sys.SF_IMMUTABLE | sys.UF_APPEND | sys.SF_APPEND) != 0) return error.AccessDenied;
    try requireNoAcl(fd);
    return info;
}

pub fn read(fd: c_int, buf: []u8) !usize {
    while (signalStatus() == 0) {
        const n = c.read(fd, buf.ptr, buf.len);
        if (n >= 0) return @intCast(n);
        if (c.errno(n) != .INTR) return error.ReadFailed;
    }
    return error.Aborted;
}

/// Pipes can fill after a short write. Do not change a shell's shared terminal flags.
pub const Output = struct {
    fd: c_int,
    tty: bool,
    restore: ?c_int,

    pub fn open(fd: c_int) !Output {
        const flags = c.fcntl(fd, sys.F_GETFL);
        if (flags < 0) return error.WriteFailed;
        const tty = c.isatty(fd) != 0;
        const change = !tty and flags & sys.O_NONBLOCK == 0;
        if (change and c.fcntl(fd, sys.F_SETFL, @as(c_int, flags | sys.O_NONBLOCK)) < 0) return error.WriteFailed;
        return .{ .fd = fd, .tty = tty, .restore = if (change) flags else null };
    }
    pub fn close(self: Output) void {
        if (self.restore) |flags| _ = c.fcntl(self.fd, sys.F_SETFL, flags);
    }
    pub fn send(self: Output, data: []const u8, budget: i64) !void {
        var rest = data;
        var blocked: ?i64 = null;
        while (rest.len > 0) {
            if (signalStatus() != 0) return error.Aborted;
            if (self.tty or blocked != null) {
                if (blocked == null) blocked = nowMs(.MONOTONIC);
                if (nowMs(.MONOTONIC) -| blocked.? >= budget) return error.OutputStalled;
                var fds = [_]c.pollfd{.{ .fd = self.fd, .events = c.POLL.OUT, .revents = 0 }};
                const ready = c.poll(&fds, 1, 50);
                if (ready < 0 and c.errno(ready) != .INTR) return error.WriteFailed;
                if (ready <= 0) continue;
                if (signalStatus() != 0) return error.Aborted;
            }
            const n = c.write(self.fd, rest.ptr, if (self.tty) @min(256, rest.len) else rest.len);
            if (n > 0) {
                rest = rest[@intCast(n)..];
                blocked = null;
                continue;
            }
            if (n == 0) return error.WriteFailed;
            switch (c.errno(n)) {
                .INTR => continue,
                .AGAIN => if (blocked == null) {
                    blocked = nowMs(.MONOTONIC);
                },
                else => return error.WriteFailed,
            }
        }
    }
};

pub fn write(fd: c_int, data: []const u8) !void {
    var remaining = data;
    while (remaining.len != 0) {
        const n = c.write(fd, remaining.ptr, remaining.len);
        if (n > 0) {
            remaining = remaining[@intCast(n)..];
            continue;
        }
        if (n == 0) return error.WriteFailed;
        switch (c.errno(n)) {
            .INTR => if (signalStatus() != 0) return error.Aborted,
            .AGAIN => {
                var p = [_]c.pollfd{.{ .fd = fd, .events = c.POLL.OUT, .revents = 0 }};
                if (try std.posix.poll(&p, 5000) == 0) return error.OutputStalled;
            },
            else => return error.WriteFailed,
        }
    }
}
