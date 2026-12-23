//! One batch, one owner, up to four producers. Control and completion never need a free data slot.
const std = @import("std");
const c = std.c;
const os = @import("platform.zig");
const limits = @import("limits.zig");
const Bytes = []const u8;

pub const Gate = struct {
    mutex: c.pthread_mutex_t = c.PTHREAD_MUTEX_INITIALIZER,
    changed: c.pthread_cond_t = c.PTHREAD_COND_INITIALIZER,

    pub fn lock(self: *Gate) void {
        if (c.pthread_mutex_lock(&self.mutex) != .SUCCESS) @panic("lock");
    }
    pub fn unlock(self: *Gate) void {
        if (c.pthread_mutex_unlock(&self.mutex) != .SUCCESS) @panic("unlock");
    }
    pub fn wait(self: *Gate) void {
        if (c.pthread_cond_wait(&self.changed, &self.mutex) != .SUCCESS) @panic("wait");
    }
    // A Cancel can be set without holding this gate. Use a relative timeout so a wall
    // clock adjustment cannot strand a reader that is waiting for someone else's work.
    extern "c" fn pthread_cond_timedwait_relative_np(*c.pthread_cond_t, *c.pthread_mutex_t, *const c.timespec) c.E;
    pub fn waitCancellable(self: *Gate, cancel: ?*const os.Cancel) !void {
        if (cancel) |token| try token.check();
        switch (pthread_cond_timedwait_relative_np(&self.changed, &self.mutex, &.{ .sec = 0, .nsec = 10 * std.time.ns_per_ms })) {
            .SUCCESS, .TIMEDOUT, .INTR => {},
            else => return error.WaitFailed,
        }
        if (cancel) |token| try token.check();
    }
    pub fn wake(self: *Gate) void {
        if (c.pthread_cond_broadcast(&self.changed) != .SUCCESS) @panic("wake");
    }
    pub fn deinit(self: *Gate) void {
        _ = c.pthread_cond_destroy(&self.changed);
        _ = c.pthread_mutex_destroy(&self.mutex);
    }
};

pub const Ticket = struct {
    generation: u64,
    run: u64,
    operation: u64,

    pub fn at(self: Ticket, index: usize) Ticket {
        return .{ .generation = self.generation, .run = self.run, .operation = self.operation + index };
    }
};

pub const Clock = struct {
    ctx: ?*anyopaque = null,
    get: *const fn (?*anyopaque) i64 = monotonic,
    sleep: *const fn (?*anyopaque, u32) anyerror!void = delay,
    fn delay(_: ?*anyopaque, ms: u32) !void {
        var fds: [0]c.pollfd = .{};
        const n = c.poll(&fds, 0, @intCast(ms));
        if (n < 0 and c.errno(n) != .INTR) return error.WaitFailed;
    }

    fn monotonic(_: ?*anyopaque) i64 {
        return os.nowMs(.MONOTONIC);
    }
    pub fn now(self: Clock) i64 {
        return self.get(self.ctx);
    }
};

pub const Timing = struct {
    wall: i64,
    ticks: i64,

    pub fn begin(clock: Clock) Timing {
        return .{ .wall = os.nowMs(.REALTIME), .ticks = clock.now() };
    }
    pub fn elapsed(self: Timing, clock: Clock, timestamp: ?i64, prior: ?i64) ?i64 {
        if (prior) |ms| return ms;
        if (timestamp != null and timestamp.? < self.wall) return null;
        return @max(0, clock.now() -| self.ticks);
    }
};

/// Final data borrows the job's arena through join and drain. Updates own independent bytes.
pub const Result = struct {
    text: Bytes,
    content: ?[]const @import("protocol/message.zig").Block = null,
    structured: ?@import("protocol/wire.zig").Structured = null,
    details: ?@import("protocol/wire.zig").Raw = null,
    is_error: bool = false,
    aborted: bool = false,
    terminate: bool = false,
    process_unknown: bool = false,
    duration: ?i64 = null,
    timestamp: ?i64 = null,
    usage: ?@import("protocol/message.zig").Usage = null,

    pub fn failure(reason: Bytes) Result {
        return .{ .text = reason, .is_error = true };
    }
    pub fn fromError(err: anyerror) Result {
        return .{ .text = @errorName(err), .is_error = true, .aborted = err == error.Aborted };
    }
    pub fn cancelled() Result {
        return .{ .text = "Operation aborted", .is_error = true, .aborted = true };
    }
};

pub const Packet = struct {
    index: usize,
    content: union(enum) { update: []u8, terminal: Result },

    pub fn deinit(self: Packet, gpa: std.mem.Allocator) void {
        if (self.content == .update) gpa.free(self.content.update);
    }
};

pub const Mailbox = struct {
    gpa: std.mem.Allocator,
    cancel: *os.Cancel,
    first: Ticket,
    count: usize,
    gate: Gate = .{},
    slots: [limits.max.tasks]Slot = @splat(.{}),
    ring: [limits.max.events + limits.max.tasks]Packet = undefined,
    head: usize = 0,
    len: usize = 0,
    updates: usize = 0,
    queued_bytes: usize = 0,
    finished: usize = 0,
    issued: u64 = 0,
    serving: u64 = 0,

    const Slot = struct { closed: bool = false, final: ?Result = null, preview_index: ?usize = null };

    pub fn init(gpa: std.mem.Allocator, cancel: *os.Cancel, first: Ticket, count: usize) !Mailbox {
        if (count == 0 or count > limits.max.tasks or first.operation > std.math.maxInt(u64) - (count - 1)) return error.LimitExceeded;
        return .{ .gpa = gpa, .cancel = cancel, .first = first, .count = count };
    }

    pub fn deinit(self: *Mailbox) void {
        for (0..self.len) |i| self.ring[(self.head + i) % self.ring.len].deinit(self.gpa);
        self.gate.deinit();
    }

    fn slotIndex(self: *const Mailbox, ticket: Ticket) ?usize {
        if (ticket.generation != self.first.generation or ticket.run != self.first.run or ticket.operation < self.first.operation) return null;
        const index = ticket.operation - self.first.operation;
        return if (index < self.count) @intCast(index) else null;
    }

    fn enqueue(self: *Mailbox, p: Packet) void {
        self.ring[(self.head + self.len) % self.ring.len] = p;
        self.len += 1;
        self.gate.wake();
    }

    pub fn stop(self: *Mailbox) void {
        self.gate.lock();
        defer self.gate.unlock();
        self.cancel.stop();
        self.gate.wake();
    }

    /// A rejected late update never takes ownership. Blocking here is producer-only.
    pub fn post(self: *Mailbox, key: Ticket, data: Bytes) !void {
        try self.publish(key, data, true);
    }

    /// A replaceable preview must never block subprocess draining or cancellation.
    pub fn preview(self: *Mailbox, key: Ticket, data: Bytes) !void {
        try self.publish(key, data, false);
    }

    fn publish(self: *Mailbox, key: Ticket, data: Bytes, wait: bool) !void {
        const i = self.slotIndex(key) orelse return;
        if (data.len > limits.max.queued_bytes) return error.LimitExceeded;
        self.gate.lock();
        defer self.gate.unlock();
        while (true) {
            if (self.slots[i].closed) return;
            if (!wait and self.cancel.stopped()) return;
            try self.cancel.check();
            if (!wait) if (self.slots[i].preview_index) |pos| {
                const old = self.ring[pos].content.update;
                const other_bytes = self.queued_bytes - old.len;
                if (data.len > limits.max.queued_bytes - other_bytes) return;
                self.ring[pos].content.update = try self.gpa.dupe(u8, data);
                self.gpa.free(old);
                self.queued_bytes = other_bytes + data.len;
                return;
            };
            if (self.updates < limits.max.events and data.len <= limits.max.queued_bytes - self.queued_bytes) break;
            if (!wait) return;
            self.gate.wait();
        }
        const copy = try self.gpa.dupe(u8, data);
        if (!wait) self.slots[i].preview_index = (self.head + self.len) % self.ring.len;
        self.updates += 1;
        self.queued_bytes += data.len;
        self.enqueue(.{ .index = i, .content = .{ .update = copy } });
    }

    /// First terminal wins. end(result) resolves without enqueuing a terminal event.
    pub fn finish(self: *Mailbox, key: Ticket, terminal: ?Result, emit: bool) void {
        const i = self.slotIndex(key) orelse return;
        self.gate.lock();
        defer self.gate.unlock();
        if (self.slots[i].closed) return;
        self.slots[i] = .{ .closed = true, .final = terminal };
        self.finished += 1;
        if (emit) if (terminal) |v| self.enqueue(.{ .index = i, .content = .{ .terminal = v } });
        self.gate.wake();
    }

    pub fn result(self: *Mailbox, key: Ticket) ?Result {
        const i = self.slotIndex(key) orelse return null;
        self.gate.lock();
        defer self.gate.unlock();
        while (!self.slots[i].closed) self.gate.wait();
        return self.slots[i].final;
    }

    pub fn register(self: *Mailbox) u64 {
        self.gate.lock();
        defer self.gate.unlock();
        const id = self.issued;
        self.issued += 1;
        return id;
    }

    /// Each registration takes one packet in FIFO order. Invoke listeners only after returning.
    pub fn take(self: *Mailbox, id: u64) ?Packet {
        self.gate.lock();
        defer self.gate.unlock();
        while (self.serving != id or (self.len == 0 and self.finished < self.count)) self.gate.wait();
        self.serving += 1;
        defer self.gate.wake();
        if (self.len == 0) return null;
        const p = self.ring[self.head];
        if (self.slots[p.index].preview_index == self.head) self.slots[p.index].preview_index = null;
        self.head = (self.head + 1) % self.ring.len;
        self.len -= 1;
        if (p.content == .update) {
            self.updates -= 1;
            self.queued_bytes -= p.content.update.len;
        }
        return p;
    }

    pub fn next(self: *Mailbox) ?Packet {
        return self.take(self.register());
    }
};

const t = std.testing;
const sample: Ticket = .{ .generation = 2, .run = 1, .operation = 9 };

test "a slow listener receives the latest bounded preview and all ordinary updates" {
    var cancel: os.Cancel = .{};
    var q = try Mailbox.init(t.allocator, &cancel, sample, 1);
    defer q.deinit();
    try q.post(sample, "first");
    for (0..limits.max.events + 1) |_| try q.preview(sample, "stale");
    try q.preview(sample, "latest");
    try t.expectEqual(2, q.len);
    try t.expectEqual(11, q.queued_bytes);
    for ([_]Bytes{ "first", "latest" }) |s| {
        const p = q.next().?;
        defer p.deinit(t.allocator);
        try t.expectEqualStrings(s, p.content.update);
    }
    try q.preview(sample, "last");
    q.finish(sample, .{ .text = "done" }, true);
    const update = q.next().?;
    defer update.deinit(t.allocator);
    try t.expectEqualStrings("last", update.content.update);
    try t.expectEqualStrings("done", q.next().?.content.terminal.text);
    try t.expectEqual(0, q.queued_bytes);
}

test "result resolves before FIFO drain, after-end data and stale generations cannot publish" {
    var cancel: os.Cancel = .{};
    var q = try Mailbox.init(t.allocator, &cancel, sample, 1);
    defer q.deinit();
    var stale = sample;
    stale.generation -= 1;
    q.finish(stale, .{ .text = "wrong" }, true);
    try q.post(stale, "wrong");
    stale = sample;
    stale.run -= 1;
    try q.post(stale, "wrong");
    try q.post(sample.at(1), "wrong");
    var input = [_]u8{'1'};
    try q.post(sample, &input);
    input[0] = '2';
    try q.post(sample, &input);
    q.finish(sample, .{ .text = "3" }, true);
    try q.post(sample, "4");
    q.finish(sample, .{ .text = "5" }, true);
    try t.expectEqualStrings("3", q.result(sample).?.text);
    for ([_]Bytes{ "1", "2" }) |expected| {
        const p = q.next().?;
        defer p.deinit(t.allocator);
        try t.expectEqualStrings(expected, p.content.update);
    }
    try t.expectEqualStrings("3", q.next().?.content.terminal.text);
    try t.expect(q.next() == null);
}

test "drain while producing; explicit end with and without a result" {
    var cancel: os.Cancel = .{};
    var q = try Mailbox.init(t.allocator, &cancel, sample, 1);
    defer q.deinit();
    try q.post(sample, "a");
    try q.post(sample, "b");
    const a = q.next().?;
    defer a.deinit(t.allocator);
    try q.post(sample, "c");
    q.finish(sample, .{ .text = "done" }, false);
    try t.expectEqualStrings("done", q.result(sample).?.text);
    for ([_]Bytes{ "b", "c" }) |s| {
        const p = q.next().?;
        defer p.deinit(t.allocator);
        try t.expectEqualStrings(s, p.content.update);
    }
    try t.expect(q.next() == null);
}

test "registered waiters have distinct events, close wakes all remaining waiters" {
    const Waiter = struct {
        fn take(q: *Mailbox, id: u64, slot: *?Packet) void {
            slot.* = q.take(id);
        }
    };
    var cancel: os.Cancel = .{};
    var q = try Mailbox.init(t.allocator, &cancel, sample, 1);
    defer q.deinit();
    var packets: [4]?Packet = @splat(null);
    var threads: [4]std.Thread = undefined;
    for (&threads, &packets) |*thread, *p| thread.* = try std.Thread.spawn(.{}, Waiter.take, .{ &q, q.register(), p });
    try q.post(sample, "first");
    try q.post(sample, "second");
    q.finish(sample, null, false);
    for (threads) |thread| thread.join();
    defer for (packets) |p| if (p) |item| item.deinit(t.allocator);
    try t.expectEqualStrings("first", packets[0].?.content.update);
    try t.expectEqualStrings("second", packets[1].?.content.update);
    try t.expect(packets[2] == null and packets[3] == null and q.result(sample) == null);
}

test "a full data queue leaves space for cancellation and terminal delivery" {
    const Producer = struct {
        fn run(q: *Mailbox) void {
            q.post(sample, "too late") catch |err| {
                q.finish(sample, .failure(@errorName(err)), true);
            };
        }
    };
    var cancel: os.Cancel = .{};
    var q = try Mailbox.init(t.allocator, &cancel, sample, 1);
    defer q.deinit();
    for (0..limits.max.events) |_| try q.post(sample, "x");
    const thread = try std.Thread.spawn(.{}, Producer.run, .{&q});
    q.stop();
    thread.join();
    try t.expectEqualStrings("Aborted", q.result(sample).?.text);
    try t.expectEqual(limits.max.events + 1, q.len);
}

test "monotonic timing preserves earlier timestamps and caller measurements" {
    const tick = struct {
        fn get(_: ?*anyopaque) i64 {
            return 140;
        }
    };
    const clock: Clock = .{ .get = tick.get };
    const start: Timing = .{ .wall = 1000, .ticks = 100 };
    try t.expectEqual(40, start.elapsed(clock, 1000, null).?);
    try t.expectEqual(7, start.elapsed(clock, 1001, 7).?);
    try t.expect(start.elapsed(clock, 999, null) == null);
}
