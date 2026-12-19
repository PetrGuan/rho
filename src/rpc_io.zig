//! Backpressure on an RPC response must not strand an active command. Framing and
//! output stay on the owner. Only cancellation can take effect before the current LF.
const std = @import("std");
const c = std.c;
const os = @import("platform.zig");
const Session = @import("session.zig").Session;
const wire = @import("protocol/wire.zig");
const limits = @import("limits.zig");
const Bytes = []const u8;

const Frame = struct { payload: []u8, busy_generation: ?u64 = null, retry_cancelled: bool = false };
const backlog = limits.max.queued_bytes + 8192;

/// An invalid reply envelope must not take effect during lookahead either.
pub fn replyId(gpa: std.mem.Allocator, v: std.json.Value) !?Bytes {
    const id = try wire.str(v, "id");
    const command = (wire.str(v, "type") catch null) orelse "parse";
    const echo: Bytes = id orelse "";
    if (echo.len + command.len > 16384) {
        const reserve: [256]u8 = @splat('x');
        try wire.checkFrame(gpa, .{ .type = .response, .id = id, .command = command, .success = false, .@"error" = @as(Bytes, &reserve) });
    }
    return id;
}

/// Shared non-I/O preflight. An invalid replacement is never a barrier to cancellation.
pub fn target(a: std.mem.Allocator, v: std.json.Value, new: bool, s: *Session) !?Bytes {
    if (new) {
        if (wire.field(v, "parentSession") != null) return error.ParentSessionUnsupported;
        return null;
    }
    const path = try wire.str(v, "sessionPath") orelse return error.MissingField;
    const j = s.journal orelse return error.InMemorySession;
    const id = (try j.checkChoice(a, path)) orelse path;
    s.commits.lock();
    defer s.commits.unlock();
    if (j.owns(id)) return error.SessionBusy;
    return path;
}

pub const Stream = struct {
    session: *Session,
    framer: wire.Framer,
    buffer: [16384]u8 = undefined,
    rest: Bytes = "",
    // One additional control frame and 8 KiB of lookahead before overload cancels the run.
    frames: [limits.max.events + 1]Frame = undefined,
    overloaded: bool = false,
    first: usize = 0,
    count: usize = 0,
    checked: usize = 0,
    draining: bool = false,
    applied_abort: ?usize = null,
    fence: ?usize = null,
    future_prompt: bool = false,
    bytes: usize = 0,
    eof: bool = false,
    finish_on_eof: bool = false,

    pub fn init(session: *Session) Stream {
        return .{ .session = session, .framer = .{ .allocator = session.gpa, .kind = .jsonl, .recover_jsonl = true } };
    }
    pub fn deinit(self: *Stream) void {
        while (self.pop()) |frame| self.session.gpa.free(frame.payload);
        self.framer.deinit();
    }
    pub fn onFrame(self: *Stream, _: Bytes, payload: Bytes) !void {
        try limits.check(self.count, 1, self.frames.len);
        try limits.check(self.bytes, payload.len, backlog);
        self.frames[(self.first + self.count) % self.frames.len] = .{ .payload = try self.session.gpa.dupe(u8, payload) };
        self.bytes += payload.len;
        self.count += 1;
    }
    pub fn pop(self: *Stream) ?Frame {
        if (self.count == 0) return null;
        const payload = self.frames[self.first];
        if (self.applied_abort == self.first) self.applied_abort = null;
        self.first = (self.first + 1) % self.frames.len;
        self.count -= 1;
        if (self.fence) |i| {
            if (i == 0) {
                self.fence = null;
                self.future_prompt = false;
                self.checked = 0;
            } else self.fence = i - 1;
        }
        self.checked -|= 1;
        self.bytes -= payload.payload.len;
        return payload;
    }
    /// A fatal worker failure can prevent normal dispatch of a cancellation already applied.
    pub fn takeAbort(self: *Stream) ?Bytes {
        const slot = self.applied_abort orelse return null;
        self.applied_abort = null;
        return self.frames[slot].payload;
    }
    pub fn buffered(self: *const Stream) bool {
        return self.eof or self.count != 0 or self.rest.len != 0;
    }
    fn full(self: *const Stream) bool {
        return self.count == self.frames.len or (self.count != 0 and self.bytes + self.framer.size >= backlog);
    }
    fn room(self: *const Stream) bool {
        return !self.eof and !self.full();
    }
    /// Consume the current read buffer before requesting another one. Never re-enter a command.
    pub fn receive(self: *Stream) !void {
        if (self.rest.len == 0 and self.room()) {
            const n = try os.read(0, &self.buffer);
            if (n == 0) {
                self.eof = true;
                try self.framer.end(self);
                return;
            }
            self.rest = self.buffer[0..n];
        }
        while (self.rest.len != 0 and self.room()) {
            const bytes = if (self.count == 0) self.rest.len else @min(self.rest.len, backlog - self.bytes - self.framer.size);
            const part = self.rest[0..bytes];
            const n = if (std.mem.findScalar(u8, part, '\n')) |i| i + 1 else part.len;
            try self.framer.feed(part[0..n], self);
            self.rest = self.rest[n..];
        }
    }
    pub fn started(self: *Stream, finish_on_eof: bool) void {
        self.finish_on_eof = finish_on_eof;
        self.draining = false;
        self.checked = 0;
        self.fence = null;
        self.future_prompt = false;
    }
    fn markOvertaken(self: *Stream) void {
        // Only commands overtaken by this cancellation belong to the old busy run.
        for (0..(self.fence orelse self.checked)) |i| self.frames[(self.first + i) % self.frames.len].busy_generation = self.session.generation;
        self.draining = true;
    }
    fn preempt(self: *Stream) void {
        self.markOvertaken();
        self.session.abort();
    }
    pub fn beforeContinuation(self: *Stream) !bool {
        if (self.draining) return false;
        try self.controls();
        return (self.fence orelse self.checked) != 0;
    }
    fn controls(self: *Stream) !void {
        if (self.draining) return;
        // A half-close can be observed while writing a concurrent state reply.
        defer if (!self.draining and (self.full() or (self.eof and !self.finish_on_eof) or os.signalStatus() != 0)) {
            self.overloaded = self.full() and os.signalStatus() == 0;
            self.preempt();
        };
        if (self.future_prompt) return;
        while (self.checked < self.count) {
            const frame = &self.frames[(self.first + self.checked) % self.frames.len];
            const raw = frame.payload;
            var pool = std.heap.ArenaAllocator.init(self.session.gpa);
            defer pool.deinit();
            const v = wire.parse(pool.allocator(), raw) catch |err| {
                if (err == error.OutOfMemory) return err;
                self.checked += 1;
                continue;
            };
            _ = replyId(self.session.gpa, v) catch |err| {
                if (err == error.OutOfMemory) return err;
                self.checked += 1;
                continue;
            };
            const kind = wire.str(v, "type") catch null;
            if (kind) |k| {
                const new = std.mem.eql(u8, k, "new_session");
                if (new or std.mem.eql(u8, k, "switch_session")) {
                    _ = target(pool.allocator(), v, new, self.session) catch |err| {
                        if (err == error.OutOfMemory) return err;
                        self.checked += 1;
                        continue;
                    };
                    // A successful switch cancels the old run, and on failure a following
                    // abort still targets it. Only a new prompt can change that target.
                    if (self.fence == null) self.fence = self.checked;
                }
                if (self.fence != null and std.mem.eql(u8, k, "prompt")) {
                    self.future_prompt = true;
                    return;
                }
                if (std.mem.eql(u8, k, "abort_retry") and self.fence == null and !frame.retry_cancelled and self.session.abortRetry()) {
                    self.markOvertaken();
                    self.applied_abort = (self.first + self.checked) % self.frames.len;
                    frame.retry_cancelled = true;
                    return;
                }
                if (std.mem.eql(u8, k, "abort")) {
                    self.applied_abort = (self.first + self.checked) % self.frames.len;
                    self.preempt();
                    return;
                }
            }
            self.checked += 1;
        }
    }
    fn waitWritable(self: *Stream, last: i64) !void {
        const running = self.session.busy();
        while (true) {
            if (running) {
                if (self.rest.len != 0 and self.room()) try self.receive();
                try self.controls();
            }
            const left = 5000 - (os.nowMs(.MONOTONIC) -| last);
            if (left <= 0) return error.OutputStalled;
            const read_input = running and !self.draining and self.room() and os.signalStatus() == 0;
            var fds = [_]c.pollfd{ .{ .fd = 1, .events = c.POLL.OUT, .revents = 0 }, .{ .fd = if (read_input) 0 else -1, .events = c.POLL.IN, .revents = 0 } };
            const n = c.poll(&fds, fds.len, @intCast(@min(left, 5000)));
            if (n < 0) {
                if (c.errno(n) == .INTR) continue;
                return error.WriteFailed;
            }
            if (n == 0) return error.OutputStalled;
            if (read_input and fds[1].revents != 0) {
                try self.receive();
                try self.controls();
            }
            if (fds[0].revents != 0) return;
        }
    }
    test "an early retry cancellation keeps the busy identity and is consumed only once" {
        const t = std.testing;
        var s = Session{ .gpa = t.allocator, .cwd = "/", .system = "", .model = .{ .id = "m" }, .provider = undefined, .retrying = true };
        defer s.deinit();
        var io = Stream.init(&s);
        defer io.deinit();
        try io.onFrame("", "{\"type\":\"get_state\"}");
        try io.onFrame("", "{\"type\":\"prompt\",\"message\":\"not a new run\"}");
        try io.onFrame("", "{\"type\":\"abort_retry\"}");
        try io.controls();
        try t.expect(s.cancel.stopped() and io.draining);
        for (0..2) |_| {
            const row = io.pop().?;
            defer t.allocator.free(row.payload);
            try t.expectEqual(s.generation, row.busy_generation.?);
        }
        s.cancel = .{};
        s.generation += 1;
        io.started(false);
        try io.controls();
        const ack = io.pop().?;
        defer t.allocator.free(ack.payload);
        try t.expect(!s.cancel.stopped() and ack.retry_cancelled);
    }
    pub fn write(self: *Stream, data: Bytes) !void {
        var rest = data;
        var blocked: ?i64 = null;
        while (rest.len > 0) {
            const n = c.write(1, rest.ptr, rest.len);
            if (n > 0) {
                rest = rest[@intCast(n)..];
                blocked = null;
                if (rest.len != 0) try self.waitWritable(os.nowMs(.MONOTONIC));
                continue;
            }
            if (n == 0) return error.WriteFailed;
            switch (c.errno(n)) {
                .INTR => continue,
                .AGAIN => {
                    if (blocked == null) blocked = os.nowMs(.MONOTONIC);
                    try self.waitWritable(blocked.?);
                },
                else => return error.WriteFailed,
            }
        }
    }
};
