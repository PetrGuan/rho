//! One owner per credential store, across replacements of a host's model runtime.
//! Pi core/{model-runtime,runtime-credentials,agent-session-runtime}.ts (MIT, Earendil Inc.).
const std = @import("std");
const os = @import("../platform.zig");
const Gate = @import("../runtime.zig").Gate;
const auth = @import("store.zig");
const Provider = auth.Provider;

pub const Change = union(enum) { login: auth.Credential, logout, rotate: auth.Rotation, recover };
/// A host interaction without a file lock. Borrow its result through loginWith().
pub const Login = struct {
    ctx: *anyopaque,
    acquire: *const fn (*anyopaque, Provider, *const os.Cancel) anyerror!auth.Credential,
};
pub const Availability = struct {
    stored: ?auth.Kind = null,
    configured: bool = false,
    available_models: u32 = 0,
};
pub const Receipt = union(enum) {
    not_started: anyerror,
    not_committed: anyerror,
    unknown,
    review_required,
    deferred,
    rotation_unsaved: anyerror,
    unsynchronized: struct { storage: auth.Outcome, cause: anyerror },
    synchronized: auth.Outcome,
};

pub const Storage = struct {
    ctx: *anyopaque,
    // Once committed, return the storage outcome even if cancelled before returning.
    write: *const fn (*anyopaque, Provider, Change, bool, *const os.Cancel) anyerror!auth.Outcome,
    // Only the full file backend interprets rotation receipts around an external inspector.
    inspect: ?*const fn (*anyopaque, Local, Provider, bool, *const os.Cancel) anyerror!Availability = null,

    pub fn file(store: *auth.Store) Storage {
        return .{ .ctx = store, .write = persist, .inspect = inspectFile };
    }
    fn inspectFile(ctx: *anyopaque, local: Local, id: Provider, review: bool, cancel: *const os.Cancel) !Availability {
        const store: *auth.Store = @ptrCast(@alignCast(ctx));
        const check = try store.check(id, cancel);
        if (check.pending orelse review) return error.RotationNeedsReview;
        try cancel.check();
        const candidate = try local.inspect(local.ctx, id, cancel);
        // The inspector may see a replacement account after the provider lock was released.
        try check.verify(store, id, candidate.stored, cancel);
        return candidate;
    }
    fn assign(ctx: *anyopaque, _: ?auth.Credential) !?auth.Credential {
        const credential: *const auth.Credential = @ptrCast(@alignCast(ctx));
        return credential.*;
    }
    fn persist(ctx: *anyopaque, id: Provider, change: Change, review: bool, cancel: *const os.Cancel) !auth.Outcome {
        const store: *auth.Store = @ptrCast(@alignCast(ctx));
        return switch (change) {
            .login => |credential| blk: {
                var value = credential;
                break :blk store.modify(id, .{ .ctx = &value, .apply = assign, .review = review }, cancel);
            },
            .logout => store.logout(id, review, cancel),
            .rotate => |rotation| store.rotate(id, rotation, cancel),
            .recover => store.recover(id, cancel),
        };
    }
};

/// Local provider composition only. No requests, writes or publication inside the callback.
pub const Local = struct {
    ctx: *anyopaque,
    inspect: *const fn (*anyopaque, Provider, *const os.Cancel) anyerror!Availability,
};

const Job = struct { id: Provider, writer: bool, cancel: *os.Cancel, review: bool = false };
const Slot = struct { current: ?*Job = null, view: ?Availability = null };

pub const Owner = struct {
    storage: Storage,
    gate: Gate = .{},
    epoch: u64 = 0,
    closed: bool = false,
    review: std.EnumSet(Provider) = .empty,
    slots: [std.enums.values(Provider).len]Slot = @splat(.{}),
    // Bounded FIFO of borrowed calls. Removal on cancellation cannot leave a ticket gap.
    jobs: [32]*Job = undefined,
    len: usize = 0,

    pub fn deinit(self: *Owner) void {
        std.debug.assert(self.len == 0);
        self.gate.deinit();
    }
    fn retire(self: *Owner) void {
        for (self.jobs[0..self.len]) |job| job.cancel.stop();
        self.slots = @splat(.{});
        self.gate.wake();
    }
    /// Reuse a Runtime for a shared session service. Replace only when its bindings change.
    pub fn replace(self: *Owner, local: Local) !Runtime {
        self.gate.lock();
        defer self.gate.unlock();
        if (self.closed) return error.RuntimeClosed;
        self.epoch = try std.math.add(u64, self.epoch, 1);
        self.retire();
        return .{ .owner = self, .epoch = self.epoch, .local = local };
    }
    /// Exit waits for all generations, including rotations that can no longer be cancelled.
    pub fn close(self: *Owner) void {
        self.gate.lock();
        defer self.gate.unlock();
        self.closed = true;
        self.retire();
        while (self.len != 0) self.gate.wait();
    }
    fn remove(self: *Owner, job: *Job) void {
        const slot = &self.slots[@backingInt(job.id)];
        if (slot.current == job) slot.current = null;
        for (self.jobs[0..self.len], 0..) |other, i| {
            if (other != job) continue;
            self.len -= 1;
            std.mem.copyForwards(*Job, self.jobs[i..self.len], self.jobs[i + 1 .. self.len + 1]);
            self.gate.wake();
            return;
        }
        unreachable;
    }
    fn leave(self: *Owner, job: *Job) void {
        self.gate.lock();
        defer self.gate.unlock();
        self.remove(job);
    }
    fn blocked(self: *Owner, job: *Job) bool {
        for (self.jobs[0..self.len]) |other| {
            if (other == job) break;
            if (other.writer and other.id == job.id) return true;
        }
        return false;
    }
};

/// Each call borrows a dedicated cancellation flag. Retirement can stop that flag too.
pub const Runtime = struct {
    owner: *Owner,
    epoch: u64,
    local: Local,

    fn live(self: Runtime) !void {
        if (self.owner.closed) return error.RuntimeClosed;
        if (self.owner.epoch != self.epoch) return error.RuntimeRetired;
    }
    pub fn view(self: Runtime, id: Provider) !?Availability {
        const owner = self.owner;
        owner.gate.lock();
        defer owner.gate.unlock();
        try self.live();
        return owner.slots[@backingInt(id)].view;
    }
    fn enter(self: Runtime, job: *Job) !void {
        const owner = self.owner;
        owner.gate.lock();
        defer owner.gate.unlock();
        try self.live();
        try job.cancel.check();
        if (owner.len == owner.jobs.len) return error.CredentialBusy;
        var scans: usize = 0;
        for (owner.jobs[0..owner.len]) |other| {
            if (other.cancel == job.cancel) return error.CancelInUse;
            if (other.id == job.id and !other.writer) scans += 1;
        }
        if (!job.writer and (scans >= 2 or owner.blocked(job))) return error.CredentialBusy;
        owner.jobs[owner.len] = job;
        owner.len += 1;
        errdefer owner.remove(job);
        while (owner.blocked(job)) try owner.gate.waitCancellable(job.cancel);
        try self.live();
        try job.cancel.check();
        // The preceding writer may have discovered an uncertain exchange while we waited.
        job.review = owner.review.contains(job.id);
        // A mutation supersedes every earlier scan, even if its own local sync fails.
        const slot = &owner.slots[@backingInt(job.id)];
        if (slot.current) |old| old.cancel.stop();
        slot.current = job;
        if (!job.writer) slot.view = null;
    }
    fn inspect(self: Runtime, job: *Job) !Availability {
        try job.cancel.check();
        const storage = self.owner.storage;
        const review = !job.writer and job.review;
        if (storage.inspect) |run| return run(storage.ctx, self.local, job.id, review, job.cancel);
        if (review) return error.RotationNeedsReview;
        return self.local.inspect(self.local.ctx, job.id, job.cancel);
    }
    fn sync(self: Runtime, job: *Job) !Availability {
        const outcome = self.inspect(job);
        const owner = self.owner;
        owner.gate.lock();
        defer owner.gate.unlock();
        try self.live();
        const slot = &owner.slots[@backingInt(job.id)];
        if (slot.current != job) return error.Superseded;
        try job.cancel.check();
        const result = outcome catch |err| {
            if (err == error.RotationNeedsReview) owner.review.insert(job.id);
            return err;
        };
        if (!result.configured and result.available_models != 0) return error.InvalidAvailability;
        if (!job.writer) owner.review.remove(job.id);
        slot.view = result;
        return result;
    }
    pub fn refresh(self: Runtime, id: Provider, cancel: *os.Cancel) !Availability {
        var job = Job{ .id = id, .writer = false, .cancel = cancel };
        try self.enter(&job);
        defer self.owner.leave(&job);
        return self.sync(&job);
    }
    /// Permanent grants have no rotation. Queue the local check behind earlier writes.
    pub fn recheck(self: Runtime, id: Provider, cancel: *os.Cancel) Receipt {
        var job = Job{ .id = id, .writer = true, .cancel = cancel };
        self.enter(&job) catch |err| return .{ .not_started = err };
        defer self.owner.leave(&job);
        if (job.review) return .review_required;
        const view_now = self.sync(&job) catch |err| return .{ .unsynchronized = .{ .storage = .unchanged, .cause = err } };
        if (view_now.stored == null) return .{ .not_committed = error.AccountNotLoggedIn };
        return .{ .synchronized = .unchanged };
    }
    /// Join the same FIFO as login/logout, without invalidating the availability view.
    pub fn use(self: Runtime, id: Provider, cancel: *os.Cancel, receiver: anytype) !void {
        var job = Job{ .id = id, .writer = true, .cancel = cancel };
        try self.enter(&job);
        defer self.owner.leave(&job);
        if (job.review) return error.RotationNeedsReview;
        try receiver.run();
    }
    /// Queue before prompting. A later logout must not slip ahead of an unfinished login.
    pub fn loginWith(self: Runtime, id: Provider, flow: Login, cancel: *os.Cancel) Receipt {
        var job = Job{ .id = id, .writer = true, .cancel = cancel };
        self.enter(&job) catch |err| return .{ .not_started = err };
        defer self.owner.leave(&job);
        const value = flow.acquire(flow.ctx, id, cancel) catch |err| return .{ .not_committed = err };
        return self.apply(&job, .{ .login = value });
    }
    pub fn change(self: Runtime, id: Provider, action: Change, cancel: *os.Cancel) Receipt {
        var job = Job{ .id = id, .writer = true, .cancel = cancel };
        self.enter(&job) catch |err| return .{ .not_started = err };
        defer self.owner.leave(&job);
        return self.apply(&job, action);
    }
    fn apply(self: Runtime, job: *Job, action: Change) Receipt {
        const owner = self.owner;
        {
            owner.gate.lock();
            defer owner.gate.unlock();
            job.cancel.check() catch |err| return .{ .not_committed = err };
            if (action == .rotate and job.review) return .review_required;
            // An abandoned prompt didn't change the account. Invalidate only at the storage boundary.
            owner.slots[@backingInt(job.id)].view = null;
        }
        const store = owner.storage;
        const outcome = store.write(store.ctx, job.id, action, job.review, job.cancel) catch |err| {
            const result: Receipt = switch (err) {
                error.RotationNeedsReview => .review_required,
                error.RotationDeferred => .deferred,
                error.WriteOutcomeUnknown => .unknown,
                error.AppliedButCleanupFailed, error.AppliedButMarkerFailed, error.AppliedButCleanupAndMarkerFailed => .{ .unsynchronized = .{ .storage = .committed, .cause = err } },
                error.RotationOutcomeUnknown, error.RotationNotSaved, error.AccountReauthorizationRequired => .{ .rotation_unsaved = err },
                error.StagingCleanupFailed => if (action == .rotate) .{ .rotation_unsaved = err } else .{ .not_committed = err },
                else => .{ .not_committed = err },
            };
            owner.gate.lock();
            defer owner.gate.unlock();
            if (err == error.AppliedButCleanupFailed) {
                owner.review.remove(job.id);
            } else if (result == .review_required or result == .deferred or result == .unsynchronized or (action == .rotate and result != .not_committed)) {
                owner.review.insert(job.id);
            }
            return result;
        };
        if (action != .rotate) {
            owner.gate.lock();
            owner.review.remove(job.id);
            owner.gate.unlock();
        }
        _ = self.sync(job) catch |err| return .{ .unsynchronized = .{ .storage = outcome, .cause = err } };
        return .{ .synchronized = outcome };
    }
};
