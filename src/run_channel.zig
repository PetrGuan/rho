//! One prompt worker; the command loop owns stdout. A borrowed event stays pinned
//! until the owner has finished every listener. There is never a second queued frame.
const std = @import("std");
const c = std.c;
const sys = @import("system");
const os = @import("platform.zig");
const Gate = @import("runtime.zig").Gate;
const Session = @import("session.zig").Session;
const msg = @import("protocol/message.zig");
const events = @import("protocol/events.zig");

const Question = @import("tools/approval.zig").Question;

pub const Run = struct {
    pub const Packet = union(enum) { event: events.Event, confirmation: *Question, before_claim };

    session: *Session,
    thread: ?std.Thread = null,
    fds: [2]c_int = .{ -1, -1 },
    gate: Gate = .{},
    input: msg.Entry = undefined,
    change: ?Session.Change = null,
    change_usage: ?msg.Usage = null,
    listener: [1]events.Listener = undefined,
    previous: events.Sink = .{},
    pending: ?Packet = null,
    failed: ?anyerror = null,
    detached: bool = false,
    event_first: bool = false,

    pub fn active(self: *const Run) bool {
        return self.thread != null;
    }
    /// Only inspect the worker's rejection after joining. Infrastructure failures stay fatal.
    pub fn recoverable(self: *const Run, err: anyerror) bool {
        if (self.active() or @import("providers/request.zig").fatal(err)) return false;
        return switch (err) {
            error.HistoryLimitExceeded, error.ToolResultsExceedHistoryBudget, error.QueuedInputRejected, error.AutoCompactionFailed, error.Aborted => true,
            else => if (self.session.rejected_model) |failure| failure == err else false,
        };
    }
    pub fn fatalChange(self: *const Run, action: Session.Action, err: anyerror) bool {
        if (self.active() or err == error.OutOfMemory or err == error.SessionWriteOutcomeUnknown or err == error.SessionSyncFailed) return true;
        const summary = action == .compact or (action == .tree and action.tree.summary != null);
        return summary and @import("providers/request.zig").fatal(err);
    }
    pub fn deinit(self: *Run) ?anyerror {
        if (self.active()) {
            self.session.abort();
            self.gate.lock();
            self.detached = true;
            self.gate.wake();
            self.gate.unlock();
            self.join();
        }
        self.releaseChange();
        if (self.fds[0] >= 0) for (self.fds) |fd| {
            _ = c.close(fd);
        };
        self.gate.deinit();
        return self.failed;
    }
    fn initPipe(self: *Run) !void {
        if (self.fds[0] >= 0) return;
        var pair: [2]c_int = undefined;
        if (c.pipe(&pair) != 0) return error.PipeFailed;
        errdefer for (pair) |fd| {
            _ = c.close(fd);
        };
        for (pair) |fd| if (fd < 3 or c.fcntl(fd, sys.F_SETFD, @as(c_int, sys.FD_CLOEXEC)) < 0) return error.PipeFailed;
        self.fds = pair;
    }
    pub fn start(self: *Run, input: msg.Message) !void {
        if (self.active()) return error.Busy;
        try self.initPipe();
        self.failed = null;
        self.input = try msg.Entry.init(self.session.gpa, input);
        errdefer self.input.pool.deinit();
        self.previous = self.session.sink;
        self.listener[0] = .{ .ctx = self, .notify = relay };
        self.session.sink = .{ .listeners = &self.listener, .beforeClaim = .{ .ctx = self, .notify = beforeClaim } };
        errdefer self.session.sink = self.previous;
        self.thread = try self.session.startWorker(self.input.message, self, done);
    }
    pub fn startChange(self: *Run, action: Session.Action) !void {
        if (self.active()) return error.Busy;
        try self.initPipe();
        self.failed = null;
        self.change_usage = null;
        self.change = try Session.Change.init(self.session, action);
        errdefer self.releaseChange();
        self.thread = try std.Thread.spawn(.{}, buildProjection, .{self});
    }
    fn buildProjection(self: *Run) void {
        self.change.?.prepare() catch |err| return done(self, err);
        done(self, null);
    }
    fn releaseChange(self: *Run) void {
        if (self.change) |*job| {
            self.change_usage = job.usage;
            job.deinit();
        }
        self.change = null;
    }
    /// The caller owns the returned bytes with session.gpa.
    pub fn finishChange(self: *Run) !Session.ChangeResult {
        defer if (!self.active()) self.releaseChange();
        if (try self.next() != null) return error.UnexpectedProjectionEvent;
        return self.change.?.apply();
    }
    fn join(self: *Run) void {
        self.thread.?.join();
        self.thread = null;
        if (self.change) |*job| return job.finishWrite();
        self.session.sink = self.previous;
        self.input.pool.deinit();
    }
    fn done(p: *anyopaque, failure: ?anyerror) void {
        const self: *Run = @ptrCast(@alignCast(p));
        self.gate.lock();
        defer self.gate.unlock();
        self.failed = failure;
        self.signal();
    }
    // One-byte blocking writes cannot fill the pipe: the next event needs an acknowledgement.
    fn signal(self: *Run) void {
        while (true) {
            const n = c.write(self.fds[1], "!", 1);
            if (n == 1) return;
            if (c.errno(n) != .INTR) {
                _ = c.close(self.fds[1]);
                self.fds[1] = -1;
                self.detached = true;
                return;
            }
        }
    }
    fn relay(ptr: *anyopaque, event: events.Event) !void {
        const self: *Run = @ptrCast(@alignCast(ptr));
        try self.post(.{ .event = event });
    }
    fn beforeClaim(ptr: *anyopaque) !void {
        const self: *Run = @ptrCast(@alignCast(ptr));
        try self.post(.before_claim);
    }
    pub fn ask(self: *Run, question: *Question) !void {
        try self.post(.{ .confirmation = question });
    }
    fn post(self: *Run, packet: Packet) !void {
        self.gate.lock();
        defer self.gate.unlock();
        if (!self.detached) {
            self.pending = packet;
            self.signal();
            while (self.pending != null and !self.detached) self.gate.wait();
        }
        if (self.detached) {
            self.session.cancel.stop();
            if (packet == .confirmation) return error.ApprovalUnavailable;
            if (packet == .event and packet.event.type == .agent_start) return error.WriteFailed;
        }
    }
    /// Wait even after SIGTERM: the cancelled turn must still commit its terminal results.
    pub fn next(self: *Run) !?Packet {
        var byte: [1]u8 = undefined;
        while (true) {
            const n = c.read(self.fds[0], &byte, 1);
            if (n == 1) break;
            if (n == 0 or c.errno(n) != .INTR) return error.RunChannelFailed;
        }
        self.gate.lock();
        const pending = self.pending;
        self.gate.unlock();
        if (pending) |event| return event;
        self.join();
        if (self.failed) |err| return err;
        return null;
    }
    pub fn release(self: *Run) void {
        self.gate.lock();
        defer self.gate.unlock();
        self.pending = null;
        self.gate.wake();
    }

    test "detaching a broken writer joins before reading a late effect failure" {
        const t = std.testing;
        const Stub = struct {
            fn send(_: *anyopaque, _: @import("session.zig").Request, _: *@import("providers/chat.zig").Decoder) anyerror!?msg.Message {
                unreachable;
            }
            fn done(r: *Run) void {
                r.gate.lock();
                defer r.gate.unlock();
                while (!r.detached) r.gate.wait();
                r.failed = error.WriteOutcomeUnknown;
            }
        };
        var ctx: u8 = 0;
        var s: Session = .{ .gpa = t.allocator, .model = .{ .id = "m" }, .system = "", .cwd = "/", .provider = .{ .ctx = &ctx, .send = Stub.send } };
        defer s.deinit();
        var run: Run = .{ .session = &s, .input = try msg.Entry.init(t.allocator, .{ .role = .user }) };
        run.thread = try std.Thread.spawn(.{}, Stub.done, .{&run});
        try t.expect(run.deinit().? == error.WriteOutcomeUnknown);
        try t.expect(!run.active());
    }

    test "buffered input cannot starve a ready borrowed event" {
        const t = std.testing;
        const Stub = struct {
            fn work() void {}
        };
        var r: Run = .{ .session = undefined, .thread = try std.Thread.spawn(.{}, Stub.work, .{}) };
        defer r.thread.?.join();
        try r.initPipe();
        defer for (r.fds) |fd| {
            _ = c.close(fd);
        };
        r.signal();
        try t.expectEqual(.input, try r.wait(-1, true, null));
        try t.expectEqual(.event, try r.wait(-1, true, null));
    }

    pub const Ready = enum { input, event, timer, stop };
    pub fn wait(self: *Run, fd: c_int, buffered: bool, timer: ?u32) !Ready {
        var fds = [_]c.pollfd{ .{ .fd = fd, .events = c.POLL.IN, .revents = 0 }, .{ .fd = if (self.active()) self.fds[0] else -1, .events = c.POLL.IN, .revents = 0 } };
        while (os.signalStatus() == 0) {
            // A signal can be delivered to a different thread; do not sleep past shutdown.
            if (buffered and (!self.active() or !self.event_first)) {
                self.event_first = true;
                return .input;
            }
            const n = c.poll(&fds, fds.len, if (buffered) 0 else @intCast(@min(timer orelse 200, 200)));
            if (n < 0) {
                if (c.errno(n) == .INTR) continue;
                return error.InputFailed;
            }
            if (n == 0 and !buffered and timer != null) return .timer;
            if (fds[1].revents != 0 and (self.event_first or fds[0].revents == 0)) {
                self.event_first = false;
                return .event;
            }
            if (buffered or fds[0].revents != 0) {
                self.event_first = true;
                return .input;
            }
        }
        return .stop;
    }
};
