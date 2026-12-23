const std = @import("std");
const t = std.testing;
const os = @import("../platform.zig");
const Gate = @import("../runtime.zig").Gate;
const auth = @import("store.zig");
const sync = @import("runtime.zig");
const Provider = auth.Provider;
const Owner = sync.Owner;
const Runtime = sync.Runtime;
const login = sync.Change{ .login = .{ .api_key = "synthetic" } };
const count = std.enums.values(Provider).len;

const Pause = struct {
    gate: Gate = .{},
    entered: bool = false,
    released: bool = false,

    fn block(self: *Pause) !void {
        self.gate.lock();
        defer self.gate.unlock();
        self.entered = true;
        self.gate.wake();
        const start = os.nowMs(.MONOTONIC);
        while (!self.released) {
            if (os.nowMs(.MONOTONIC) - start > 3000) return error.BlockTimeout;
            try self.gate.waitCancellable(&.{});
        }
    }
    fn wait(self: *Pause) !void {
        self.gate.lock();
        defer self.gate.unlock();
        const start = os.nowMs(.MONOTONIC);
        while (!self.entered) {
            if (os.nowMs(.MONOTONIC) - start > 1500) return error.StartTimeout;
            try self.gate.waitCancellable(&.{});
        }
    }
    fn release(self: *Pause) void {
        self.gate.lock();
        defer self.gate.unlock();
        self.released = true;
        self.gate.wake();
    }
};

const Fake = struct {
    gate: Gate = .{},
    foreground: os.Cancel = .{},
    saved: [count]bool = @splat(false),
    writes: [count]usize = @splat(0),
    post_commit: [count]?*Pause = @splat(null),
    inspection: ?*Pause = null,
    write_error: ?anyerror = null,
    scan_error: ?anyerror = null,
    scans: usize = 0,

    fn owner(self: *Fake) Owner {
        return .{ .storage = .{ .ctx = self, .write = write } };
    }
    fn local(self: *Fake) sync.Local {
        return .{ .ctx = self, .inspect = inspect };
    }
    fn write(ctx: *anyopaque, id: Provider, op: sync.Change, _: bool, cancel: *const os.Cancel) !auth.Outcome {
        const self: *Fake = @ptrCast(@alignCast(ctx));
        try cancel.check();
        const i = @backingInt(id);
        self.gate.lock();
        const old = self.saved[i];
        const next = op != .logout;
        const err = self.write_error;
        self.writes[i] += 1;
        if (err == null or err.? == error.AppliedButCleanupFailed or err.? == error.AppliedButMarkerFailed or err.? == error.AppliedButCleanupAndMarkerFailed) self.saved[i] = next;
        const delay = self.post_commit[i];
        self.post_commit[i] = null;
        self.gate.unlock();
        if (err) |problem| return problem;
        if (delay) |pause| try pause.block();
        return if (old == next) .unchanged else .committed;
    }
    fn inspect(ctx: *anyopaque, id: Provider, _: *const os.Cancel) !sync.Availability {
        const self: *Fake = @ptrCast(@alignCast(ctx));
        self.gate.lock();
        self.scans += 1;
        const saved = self.saved[@backingInt(id)];
        const err = self.scan_error;
        const delay = self.inspection;
        self.inspection = null;
        self.gate.unlock();
        // Return a stale result even when stopped, to verify the publication guard.
        if (delay) |pause| try pause.block();
        if (err) |problem| return problem;
        return if (saved) .{ .stored = .api_key, .configured = true, .available_models = 2 } else .{};
    }
};

const Task = struct {
    runtime: Runtime,
    id: Provider = .openai,
    change: ?sync.Change,
    prompt: ?*Pause = null,
    cancel: os.Cancel = .{},
    receipt: sync.Receipt = undefined,
    result: anyerror!sync.Availability = undefined,
    thread: ?std.Thread = null,
    done: std.atomic.Value(bool) = .init(false),

    fn acquire(ctx: *anyopaque, _: Provider, _: *const os.Cancel) !auth.Credential {
        const prompt: *Pause = @ptrCast(@alignCast(ctx));
        try prompt.block();
        return login.login;
    }
    fn run(self: *Task) void {
        if (self.prompt) |prompt| {
            self.receipt = self.runtime.loginWith(self.id, .{ .ctx = prompt, .acquire = acquire }, &self.cancel);
        } else if (self.change) |op| {
            self.receipt = self.runtime.change(self.id, op, &self.cancel);
        } else self.result = self.runtime.refresh(self.id, &self.cancel);
        self.done.store(true, .release);
    }
    fn start(self: *Task) !void {
        self.thread = try std.Thread.spawn(.{}, run, .{self});
    }
    fn join(self: *Task) void {
        if (self.thread) |thread| thread.join();
        self.thread = null;
    }
};

fn waitFor(owner: *Owner, len: usize, closed: bool) !void {
    owner.gate.lock();
    defer owner.gate.unlock();
    const start = os.nowMs(.MONOTONIC);
    while (owner.len != len or owner.closed != closed) {
        if (os.nowMs(.MONOTONIC) - start > 1000) return error.RegistrationTimeout;
        try owner.gate.waitCancellable(&.{});
    }
}

test "the order starts before login interaction, and retirement prevents its late result being saved" {
    for ([_]Provider{ .openai, .anthropic, .google, .@"github-copilot" }) |id| {
        for ([_]bool{ false, true }) |retire| try loginOrder(id, retire);
    }
}

fn loginOrder(id: Provider, retire: bool) !void {
    const index = @backingInt(id);
    var fake = Fake{};
    defer fake.gate.deinit();
    var owner = fake.owner();
    defer owner.deinit();
    const r = try owner.replace(fake.local());
    var pause = Pause{};
    defer pause.gate.deinit();
    var first = Task{ .runtime = r, .id = id, .change = null, .prompt = &pause };
    try first.start();
    defer first.join();
    defer pause.release();
    try pause.wait();
    var last = Task{ .runtime = r, .id = id, .change = .logout };
    try last.start();
    defer last.join();
    defer pause.release();
    try waitFor(&owner, 2, false);
    try t.expectEqual(0, fake.writes[index]);
    if (retire) _ = try owner.replace(fake.local());
    pause.release();
    first.join();
    last.join();
    if (retire) {
        try t.expectEqual(error.Aborted, first.receipt.not_committed);
        try t.expect(last.receipt == .not_started);
        try t.expectEqual(0, fake.writes[index]);
    } else {
        try t.expectEqual(.committed, first.receipt.synchronized);
        try t.expectEqual(.committed, last.receipt.synchronized);
        try t.expectEqual(2, fake.writes[index]);
    }
    try t.expect(!fake.saved[index]);
}

test "a cancelled login prompt preserves the existing confirmed view" {
    var fake = Fake{};
    defer fake.gate.deinit();
    var owner = fake.owner();
    defer owner.deinit();
    const r = try owner.replace(fake.local());
    try t.expectEqual(.committed, r.change(.openai, login, &fake.foreground).synchronized);
    const before = (try r.view(.openai)).?;
    var pause = Pause{};
    defer pause.gate.deinit();
    var task = Task{ .runtime = r, .change = null, .prompt = &pause };
    try task.start();
    defer task.join();
    defer pause.release();
    try pause.wait();
    try t.expectEqual(before, (try r.view(.openai)) orelse return error.ViewLost);
    task.cancel.stop();
    pause.release();
    task.join();
    try t.expectEqual(error.Aborted, task.receipt.not_committed);
    try t.expectEqual(before, (try r.view(.openai)).?);
    try t.expectEqual(1, fake.writes[0]);
}

test "same provider FIFO includes synchronization; a cancelled waiter leaves no gap or effect" {
    var fake = Fake{};
    defer fake.gate.deinit();
    var owner = fake.owner();
    defer owner.deinit();
    const r = try owner.replace(fake.local());
    var pause = Pause{};
    defer pause.gate.deinit();
    fake.inspection = &pause;
    var first = Task{ .runtime = r, .change = login };
    try first.start();
    defer first.join();
    defer pause.release();
    try pause.wait();
    try t.expect(try r.view(.openai) == null);
    try t.expectError(error.CredentialBusy, r.refresh(.openai, &fake.foreground));
    var cancelled = Task{ .runtime = r, .change = .logout };
    try cancelled.start();
    defer cancelled.join();
    try waitFor(&owner, 2, false);
    var last = Task{ .runtime = r, .change = .logout };
    try last.start();
    defer last.join();
    try waitFor(&owner, 3, false);
    cancelled.cancel.stop();
    cancelled.join();
    try t.expectEqual(error.Aborted, cancelled.receipt.not_started);
    try t.expectEqual(.committed, r.change(.google, login, &fake.foreground).synchronized);
    try t.expectEqual(2, (try r.view(.google)).?.available_models);
    try waitFor(&owner, 2, false);
    try t.expect(!last.done.load(.acquire));
    pause.release();
    first.join();
    last.join();
    try t.expectEqual(.committed, first.receipt.synchronized);
    try t.expectEqual(.committed, last.receipt.synchronized);
    try t.expectEqual(2, fake.writes[@backingInt(Provider.openai)]);
    try t.expectEqual(sync.Availability{}, (try r.view(.openai)).?);
    try t.expect((try r.view(.google)).?.configured);
}

test "neither stale availability nor a stale failure can resurrect a logged-out provider" {
    for ([_]bool{ false, true }) |failure| {
        var fake = Fake{};
        defer fake.gate.deinit();
        var owner = fake.owner();
        defer owner.deinit();
        const r = try owner.replace(fake.local());
        try t.expectEqual(.committed, r.change(.openai, login, &fake.foreground).synchronized);
        try t.expect((try r.view(.openai)).?.configured);
        var pause = Pause{};
        defer pause.gate.deinit();
        fake.inspection = &pause;
        if (failure) fake.scan_error = error.OldError;
        var stale = Task{ .runtime = r, .change = null };
        try stale.start();
        defer stale.join();
        defer pause.release();
        try pause.wait();
        fake.scan_error = null;
        try t.expectEqual(.committed, r.change(.openai, .logout, &fake.foreground).synchronized);
        try t.expect(stale.cancel.stopped());
        pause.release();
        stale.join();
        try t.expectError(error.Superseded, stale.result);
        try t.expectEqual(sync.Availability{}, (try r.view(.openai)).?);
    }
}

test "two slow scans do not prevent a logout or let a rejected scan supersede its predecessors" {
    var fake = Fake{};
    defer fake.gate.deinit();
    var owner = fake.owner();
    defer owner.deinit();
    const r = try owner.replace(fake.local());
    var first = Pause{};
    defer first.gate.deinit();
    var second = Pause{};
    defer second.gate.deinit();
    var a = Task{ .runtime = r, .change = null };
    var b = Task{ .runtime = r, .change = null };
    fake.inspection = &first;
    try a.start();
    defer a.join();
    defer first.release();
    try first.wait();
    try t.expectError(error.CancelInUse, r.refresh(.google, &a.cancel));
    fake.inspection = &second;
    try b.start();
    defer b.join();
    defer second.release();
    try second.wait();
    try t.expectError(error.CredentialBusy, r.refresh(.openai, &fake.foreground));
    try t.expect(!b.cancel.stopped());
    try t.expectEqual(.unchanged, r.change(.openai, .logout, &fake.foreground).synchronized);
    first.release();
    second.release();
    a.join();
    b.join();
    try t.expectError(error.Superseded, a.result);
    try t.expectError(error.Superseded, b.result);
}

test "cancellation after a mutation waits for storage or inspection and reports a committed change" {
    for ([_]bool{ false, true }) |during_sync| {
        var fake = Fake{};
        defer fake.gate.deinit();
        var owner = fake.owner();
        defer owner.deinit();
        const r = try owner.replace(fake.local());
        var pause = Pause{};
        defer pause.gate.deinit();
        if (during_sync) fake.inspection = &pause else fake.post_commit[0] = &pause;
        var first = Task{ .runtime = r, .change = login };
        try first.start();
        defer first.join();
        defer pause.release();
        try pause.wait();
        first.cancel.stop();
        try t.expect(fake.saved[0] and !first.done.load(.acquire));
        pause.release();
        first.join();
        try t.expectEqual(.committed, first.receipt.unsynchronized.storage);
        try t.expectEqual(error.Aborted, first.receipt.unsynchronized.cause);
        try t.expectEqual(@as(usize, @intFromBool(during_sync)), fake.scans);
        try t.expect(try r.view(.openai) == null);
        try t.expect((try r.refresh(.openai, &fake.foreground)).configured);
        try t.expectEqual(1, fake.writes[0]);
    }
}

test "write, unknown outcome, cleanup and post-commit failures are distinct; recovery only scans" {
    var fake = Fake{};
    defer fake.gate.deinit();
    var owner = fake.owner();
    defer owner.deinit();
    const r = try owner.replace(fake.local());
    fake.write_error = error.StateBusy;
    try t.expectEqual(error.StateBusy, r.change(.openai, login, &fake.foreground).not_committed);
    fake.write_error = error.WriteOutcomeUnknown;
    try t.expect(r.change(.openai, login, &fake.foreground) == .unknown);
    fake.write_error = error.AppliedButCleanupFailed;
    const cleanup = r.change(.openai, login, &fake.foreground).unsynchronized;
    try t.expectEqual(.committed, cleanup.storage);
    try t.expectEqual(error.AppliedButCleanupFailed, cleanup.cause);
    try t.expectEqual(0, fake.scans);
    fake.write_error = null;
    fake.scan_error = error.LocalCatalogFailed;
    try t.expectEqual(.unchanged, r.change(.openai, login, &fake.foreground).unsynchronized.storage);
    const logout = r.change(.openai, .logout, &fake.foreground).unsynchronized;
    try t.expectEqual(.committed, logout.storage);
    try t.expectEqual(error.LocalCatalogFailed, logout.cause);
    try t.expect(!fake.saved[0] and try r.view(.openai) == null);
    fake.scan_error = null;
    try t.expectEqual(sync.Availability{}, try r.refresh(.openai, &fake.foreground));
    try t.expectEqual(5, fake.writes[0]);
}

test "an unconfirmed marker clear never turns a confirmed publication into a safe retry" {
    var fake = Fake{};
    defer fake.gate.deinit();
    var owner = fake.owner();
    defer owner.deinit();
    const r = try owner.replace(fake.local());
    for ([_]anyerror{ error.AppliedButMarkerFailed, error.AppliedButCleanupAndMarkerFailed }) |problem| {
        fake.write_error = problem;
        const failure = r.change(.openai, login, &fake.foreground).unsynchronized;
        try t.expectEqual(.committed, failure.storage);
        try t.expectEqual(problem, failure.cause);
        try t.expectError(error.RotationNeedsReview, r.refresh(.openai, &fake.foreground));
        fake.write_error = null;
        try t.expectEqual(.committed, r.change(.openai, .logout, &fake.foreground).synchronized);
        try t.expectEqual(sync.Availability{}, try r.refresh(.openai, &fake.foreground));
    }
}

test "shutdown waits for writes of the current runtime and two replacements ago" {
    var fake = Fake{};
    defer fake.gate.deinit();
    var owner = fake.owner();
    defer owner.deinit();
    var old = Pause{};
    defer old.gate.deinit();
    var now = Pause{};
    defer now.gate.deinit();
    fake.post_commit[0] = &old;
    fake.post_commit[@backingInt(Provider.google)] = &now;
    const r = try owner.replace(fake.local());
    var first = Task{ .runtime = r, .change = login };
    try first.start();
    defer first.join();
    defer old.release();
    try old.wait();
    _ = try owner.replace(fake.local());
    const next = try owner.replace(fake.local());
    try t.expectEqual(error.RuntimeRetired, r.change(.openai, .logout, &fake.foreground).not_started);
    try t.expectError(error.RuntimeRetired, r.refresh(.openai, &fake.foreground));
    var current = Task{ .runtime = next, .change = login, .id = .google };
    try current.start();
    defer current.join();
    defer now.release();
    try now.wait();
    const Exit = struct {
        fn run(service: *Owner, done: *std.atomic.Value(bool)) void {
            service.close();
            done.store(true, .release);
        }
    };
    var closed = std.atomic.Value(bool).init(false);
    const exit = try std.Thread.spawn(.{}, Exit.run, .{ &owner, &closed });
    defer exit.join();
    defer old.release();
    defer now.release();
    try waitFor(&owner, 2, true);
    try t.expectError(error.RuntimeClosed, owner.replace(fake.local()));
    try t.expect(current.cancel.stopped() and first.cancel.stopped());
    now.release();
    current.join();
    try t.expectEqual(.committed, current.receipt.unsynchronized.storage);
    try t.expect(!closed.load(.acquire));
    old.release();
    first.join();
    try t.expectEqual(.committed, first.receipt.unsynchronized.storage);
    try t.expectEqual(0, fake.scans);
}
