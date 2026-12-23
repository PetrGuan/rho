//! Owner-side lifetime for external, isolated workers. No interpreter or host execution fallback.
//! Pi codemode/runtime/{host,execution}.ts (MIT, Earendil Inc.).
const std = @import("std");
const limits = @import("limits.zig");
const Bytes = []const u8;
pub const Cancel = @import("platform.zig").Cancel;
pub const Clock = @import("runtime.zig").Clock;
pub const Id = u64;
pub const discovery = @import("tool_discovery.zig");

test {
    _ = discovery;
}

/// Enqueue callbacks on the owner; never re-enter Pool. Spawn either returns
/// with a worker that will report exited(), or fails with no live worker.
/// Source bytes are borrowed for spawn only, not for the lifetime of the VM.
pub const Launcher = struct {
    ctx: *anyopaque,
    spawn: *const fn (*anyopaque, Id, Bytes, i64) anyerror!void,
    stop: *const fn (*anyopaque, Id) void,
};
pub const Result = union(enum) {
    success: struct { value: Bytes, store_writes: Bytes = "" },
    cancelled,
    timed_out,
    crashed,
    launch_failed,
    output_limit,
};
pub const Reply = struct { call: u64, bytes: Bytes };
const Pending = struct { call: u64, cancel: *Cancel };
const Job = struct {
    id: Id,
    source: Bytes,
    deadline: ?i64,
    live: bool = false,
    result: ?Result = null,
    pending: std.ArrayList(Pending) = .empty,
    unsent: std.ArrayList(Reply) = .empty,
    last_call: ?u64 = null,
};

pub const Pool = struct {
    gpa: std.mem.Allocator,
    launcher: ?Launcher = null,
    capacity: usize = 2,
    clock: Clock = .{},
    live: usize = 0,
    settled: u64 = 0,
    exits: u64 = 0,
    closed: bool = false,
    jobs: std.ArrayList(Job) = .empty,
    bytes: usize = 0,
    last: Id = 0,

    pub fn submit(self: *Pool, source: Bytes, timeout_ms: u32) !Id {
        if (self.closed) return error.SandboxClosed;
        if (self.launcher == null) return error.IsolationUnavailable;
        if (self.capacity == 0 or self.jobs.items.len >= limits.max.events) return error.AdmissionDenied;
        try limits.check(self.bytes, source.len, limits.max.queued_bytes);
        const id = try std.math.add(Id, self.last, 1);
        const deadline = try std.math.add(i64, self.clock.now(), timeout_ms);
        try self.jobs.ensureUnusedCapacity(self.gpa, 1);
        const copy = try self.gpa.dupe(u8, source);
        self.jobs.appendAssumeCapacity(.{ .id = id, .source = copy, .deadline = deadline });
        self.last = id;
        self.bytes += source.len;
        self.poll();
        return id;
    }

    fn find(self: *Pool, id: Id) ?*Job {
        for (self.jobs.items) |*job| if (job.id == id) return job;
        return null;
    }
    fn free(self: *Pool, bytes: Bytes) void {
        self.bytes -= bytes.len;
        self.gpa.free(bytes);
    }
    fn settle(self: *Pool, job: *Job, result: Result) void {
        if (job.result != null) return;
        job.result = result;
        self.settled += 1;
        job.deadline = null;
        self.free(job.source);
        job.source = "";
        for (job.pending.items) |call| call.cancel.stop();
        job.pending.deinit(self.gpa);
        for (job.unsent.items) |packet| self.free(packet.bytes);
        job.unsent.deinit(self.gpa);
        if (job.live) self.launcher.?.stop(self.launcher.?.ctx, job.id);
    }
    fn expire(self: *Pool, job: *Job) void {
        if (job.deadline) |due| if (self.clock.now() >= due) self.settle(job, .timed_out);
    }
    pub fn nextDeadline(self: *const Pool) ?i64 {
        var next: ?i64 = null;
        for (self.jobs.items) |job| if (job.deadline) |due| {
            next = @min(next orelse due, due);
        };
        return next;
    }
    /// The owner polls at nextDeadline, including while all worker slots are occupied.
    pub fn poll(self: *Pool) void {
        for (self.jobs.items) |*job| {
            self.expire(job);
            if (self.closed or job.result != null or job.live or self.live >= self.capacity) continue;
            const launcher = self.launcher.?;
            launcher.spawn(launcher.ctx, job.id, job.source, job.deadline.?) catch {
                self.expire(job);
                self.settle(job, .launch_failed);
                continue;
            };
            self.free(job.source);
            job.source = "";
            job.live = true;
            self.live += 1;
            self.expire(job);
        }
    }
    pub fn cancel(self: *Pool, id: Id) void {
        const job = self.find(id) orelse return;
        self.expire(job);
        self.settle(job, .cancelled);
    }
    pub fn crashed(self: *Pool, id: Id) void {
        const job = self.running(id) orelse return;
        self.settle(job, .crashed);
    }
    pub fn complete(self: *Pool, id: Id, value: Bytes, writes: Bytes) !void {
        const job = self.running(id) orelse return;
        const room = limits.max.queued_bytes - self.bytes;
        if (value.len > room or writes.len > room - value.len) return self.settle(job, .output_limit);
        errdefer self.settle(job, .output_limit);
        const output = try self.gpa.dupe(u8, value);
        errdefer self.gpa.free(output);
        const changes = try self.gpa.dupe(u8, writes);
        self.bytes += value.len + writes.len;
        self.settle(job, .{ .success = .{ .value = output, .store_writes = changes } });
    }
    /// A stop request never releases admission. Only the host's exit acknowledgement does.
    pub fn exited(self: *Pool, id: Id) void {
        const job = self.find(id) orelse return;
        if (!job.live) return;
        job.live = false;
        self.live -= 1;
        self.exits += 1;
        self.expire(job);
        self.settle(job, .crashed);
        self.poll();
    }
    fn running(self: *Pool, id: Id) ?*Job {
        const job = self.find(id) orelse return null;
        self.expire(job);
        return if (job.live and job.result == null) job else null;
    }
    /// Call IDs strictly increase. The owner keeps each token live through reply or cancellation.
    pub fn beginTool(self: *Pool, id: Id, call: u64, token: *Cancel) !void {
        const job = self.running(id) orelse return error.StaleWorker;
        if (job.last_call) |last| if (call <= last) return error.InvalidToolId;
        try limits.check(job.pending.items.len + job.unsent.items.len, 1, limits.max.events);
        try job.pending.append(self.gpa, .{ .call = call, .cancel = token });
        job.last_call = call;
    }
    pub fn reply(self: *Pool, id: Id, call: u64, bytes: Bytes) !bool {
        const job = self.running(id) orelse return false;
        for (job.pending.items, 0..) |pending, i| {
            if (pending.call != call) continue;
            _ = job.pending.swapRemove(i);
            errdefer self.settle(job, .output_limit);
            try limits.check(self.bytes, bytes.len, limits.max.queued_bytes);
            try job.unsent.ensureUnusedCapacity(self.gpa, 1);
            job.unsent.appendAssumeCapacity(.{ .call = call, .bytes = try self.gpa.dupe(u8, bytes) });
            self.bytes += bytes.len;
            return true;
        }
        return false;
    }
    pub fn takeReply(self: *Pool, id: Id, a: std.mem.Allocator) !?Reply {
        const job = self.running(id) orelse return null;
        if (job.unsent.items.len == 0) return null;
        const first = job.unsent.items[0];
        const copy = try a.dupe(u8, first.bytes);
        self.free(job.unsent.orderedRemove(0).bytes);
        return .{ .call = first.call, .bytes = copy };
    }
    /// Borrow until release(). Late messages cannot alter a published result.
    pub fn resultOf(self: *Pool, id: Id) ?Result {
        const job = self.find(id) orelse return null;
        self.expire(job);
        return job.result;
    }
    pub fn release(self: *Pool, id: Id) !void {
        for (self.jobs.items, 0..) |job, i| {
            if (job.id != id) continue;
            if (job.live or job.result == null) return error.WorkerNotReaped;
            if (job.result.? == .success) {
                self.free(job.result.?.success.value);
                self.free(job.result.?.success.store_writes);
            }
            _ = self.jobs.orderedRemove(i);
            return;
        }
        return error.StaleWorker;
    }
    pub fn close(self: *Pool) void {
        self.closed = true;
        for (self.jobs.items) |*job| {
            self.expire(job);
            self.settle(job, .cancelled);
        }
    }
    pub fn deinit(self: *Pool) !void {
        self.close();
        if (self.live != 0) return error.WorkerNotReaped;
        while (self.jobs.items.len != 0) try self.release(self.jobs.items[self.jobs.items.len - 1].id);
        self.jobs.deinit(self.gpa);
    }
};

const Fake = struct {
    now: i64 = 0,
    starts: usize = 0,
    stops: usize = 0,
    fn start(ctx: *anyopaque, _: Id, source: Bytes, _: i64) !void {
        const self: *Fake = @ptrCast(@alignCast(ctx));
        self.starts += 1;
        if (std.mem.eql(u8, source, "slow failure")) {
            self.now += 20;
            return error.ConstructionFailed;
        }
        if (std.mem.eql(u8, source, "fail")) return error.ConstructionFailed;
    }
    fn stop(ctx: *anyopaque, _: Id) void {
        const self: *Fake = @ptrCast(@alignCast(ctx));
        self.stops += 1;
    }
    fn time(ctx: ?*anyopaque) i64 {
        const self: *Fake = @ptrCast(@alignCast(ctx.?));
        return self.now;
    }
    fn pool(self: *Fake) Pool {
        return .{ .gpa = std.testing.allocator, .capacity = 1, .clock = .{ .ctx = self, .get = time }, .launcher = .{ .ctx = self, .spawn = start, .stop = stop } };
    }
};

test "denial and failed launches do not occupy admission; only actual exit admits the next live job" {
    const t = std.testing;
    var fake: Fake = .{};
    var pool = fake.pool();
    defer pool.deinit() catch unreachable;
    pool.capacity = 0;
    try t.expectError(error.AdmissionDenied, pool.submit("denied", 100));
    try t.expectEqual(0, fake.starts);
    pool.capacity = 1;
    const failed = try pool.submit("fail", 100);
    try t.expect(pool.resultOf(failed).? == .launch_failed and pool.live == 0);
    const active = try pool.submit("one", 100);
    const cancelled = try pool.submit("two", 100);
    const expired = try pool.submit("three", 5);
    const waiting = try pool.submit("four", 100);
    pool.cancel(cancelled);
    try pool.complete(active, "result", "commit");
    try t.expectError(error.WorkerNotReaped, pool.release(active));
    fake.now = 10;
    pool.poll();
    try t.expect(pool.resultOf(expired).? == .timed_out and fake.starts == 2);
    pool.exited(active);
    pool.exited(active);
    try t.expect(pool.live == 1 and pool.exits == 1 and fake.starts == 3);
    try t.expectEqualStrings("commit", pool.resultOf(active).?.success.store_writes);
    pool.exited(waiting);
    try t.expect(pool.resultOf(waiting).? == .crashed and pool.settled == 5 and pool.exits == 2);
}

test "first terminal cancels tools, drops buffered messages and disarms deadlines exactly once" {
    const t = std.testing;
    for ([_]Result{ .cancelled, .timed_out, .crashed, .{ .success = .{ .value = "ok" } } }) |winner| {
        var fake: Fake = .{};
        var pool = fake.pool();
        defer pool.deinit() catch unreachable;
        const id = try pool.submit("job", 20);
        var first: Cancel = .{};
        var second: Cancel = .{};
        try pool.beginTool(id, 1, &first);
        try pool.beginTool(id, 2, &second);
        try t.expect(try pool.reply(id, 1, "unsent"));
        switch (winner) {
            .cancelled => pool.cancel(id),
            .timed_out => fake.now = 20,
            .crashed => pool.crashed(id),
            .success => try pool.complete(id, "ok", ""),
            else => unreachable,
        }

        pool.poll();
        pool.crashed(id);
        pool.cancel(id);
        try pool.complete(id, "late", "bad");
        try t.expectEqualDeep(winner, pool.resultOf(id).?);
        try t.expect(!first.stopped() and second.stopped() and !try pool.reply(id, 2, "late"));
        try t.expect(try pool.takeReply(id, t.allocator) == null);
        try t.expect(pool.nextDeadline() == null and fake.stops == 1 and pool.settled == 1);
        try t.expectError(error.WorkerNotReaped, pool.deinit());
        pool.exited(id);
        try pool.release(id);
        try t.expectEqual(0, pool.bytes);
    }
}

test "deadlines take precedence at close and after slow construction; unsent bytes count until discarded" {
    const t = std.testing;
    var fake: Fake = .{};
    var pool = fake.pool();
    defer pool.deinit() catch unreachable;
    const failed = try pool.submit("slow failure", 10);
    try t.expect(pool.resultOf(failed).? == .timed_out);
    const first = try pool.submit("source", 10);
    try t.expectEqual(0, pool.bytes);
    var token: Cancel = .{};
    try pool.beginTool(first, 1, &token);
    try t.expect(try pool.reply(first, 1, "abc"));
    const filler = try t.allocator.alloc(u8, limits.max.queued_bytes - 2);
    defer t.allocator.free(filler);
    try pool.complete(first, filler, "");
    try t.expect(pool.resultOf(first).? == .output_limit);
    pool.exited(first);
    const last = try pool.submit("waiting", 10);
    fake.now += 10;
    pool.close();
    try t.expect(pool.resultOf(last).? == .timed_out);
    pool.exited(last);
}
