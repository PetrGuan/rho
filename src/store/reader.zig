//! One private-file revision at a time. Readers own independent cancellation, not the loader.
//! Pi coding-agent core/{auth-storage,models-store}.ts (MIT, Earendil Inc.).
const std = @import("std");
const dirs = @import("directory.zig");
const tree = @import("../platform/path.zig");
const os = @import("../platform.zig");
const Gate = @import("../runtime.zig").Gate;
const Allocator = std.mem.Allocator;

/// Snapshot.parse owns its result in the supplied arena. Keep the reader, allocator and
/// resolved user path alive at stable addresses until all calls and leases have ended.
pub fn Reader(comptime Snapshot: type, comptime filename: [:0]const u8, comptime Metadata: type) type {
    const retain = Metadata != void;
    return struct {
        const Self = @This();
        const Load = struct {
            version: std.c.Stat,
            pool: std.heap.ArenaAllocator,
            cancel: os.Cancel = .{},
            thread: ?std.Thread = null,
            readers: usize = 1,
            done: bool = false,
            forget: bool = false,
            result: anyerror!Snapshot = undefined,
        };
        pub const Lease = struct {
            owner: *Self,
            data: Snapshot,
            pub fn version(self: Lease) std.c.Stat {
                return self.owner.current.?.version;
            }
            pub fn check(self: Lease, cancel: *const os.Cancel) !void {
                try cancel.check();
                if (self.owner.current.?.cancel.stopped()) return error.FileChanged;
            }
            pub fn close(self: Lease) void {
                self.owner.release();
            }
        };
        gpa: Allocator,
        location: dirs.Location,
        gate: Gate = .{},
        current: ?Load = null,
        // By value only: a failed reload must not keep the old secret arena alive.
        last: if (retain) ?Metadata else void = if (retain) null else {},
        generation: u64 = 0,

        pub fn init(gpa: Allocator, user: dirs.Location) !Self {
            if (user.project) return error.InvalidAgentDir;
            return .{ .gpa = gpa, .location = user };
        }
        pub fn deinit(self: *Self) void {
            if (self.current) |*job| {
                std.debug.assert(job.readers == 0 and job.thread == null);
                job.pool.deinit();
            }
            self.gate.deinit();
        }
        pub fn open(self: *Self, create: bool) !?dirs.Directory {
            var scratch = std.heap.ArenaAllocator.init(self.gpa);
            defer scratch.deinit();
            var buf: [std.posix.PATH_MAX]u8 = undefined;
            return self.location.openUserFile(scratch.allocator(), try os.cwd(&buf), filename, create);
        }
        /// A sidecar can require opening the directory before borrow() checks the file revision.
        pub fn observeRoot(self: *Self) !?dirs.Directory {
            self.gate.lock();
            const generation = self.generation;
            self.gate.unlock();
            const observed = self.open(false);
            if (observed catch null) |dir| return dir;
            self.gate.lock();
            defer self.gate.unlock();
            if (generation == self.generation) {
                if (retain and !std.meta.isError(observed)) self.last = null;
                self.discard();
            }
            return observed;
        }
        // A pinned inode alone does not prove private permissions or current Pi exclusions.
        pub fn verifyTarget(self: *Self, root: tree.Root) !void {
            const live = try self.open(false) orelse return error.FileChanged;
            defer live.close();
            if (!tree.sameFile(try tree.stat(live.root.fd), try tree.stat(root.fd))) return error.FileChanged;
        }
        fn revision(self: *Self) !?std.c.Stat {
            const dir = try self.open(false) orelse return null;
            defer dir.close();
            const info = try tree.lookup(dir.root.fd, filename) orelse return null;
            try dir.validate(info);
            return info;
        }
        pub fn snapshot(self: *Self, a: Allocator, root: ?tree.Root, version: std.c.Stat, cancel: *const os.Cancel) !Snapshot {
            if (version.size < 0 or version.size > Snapshot.max_bytes) return error.LimitExceeded;
            const dir = try self.open(false) orelse return error.FileChanged;
            defer dir.close();
            if (root) |pinned| if (!tree.sameFile(try tree.stat(pinned.fd), try tree.stat(dir.root.fd))) return error.FileChanged;
            try dir.lockWith(cancel);
            try self.verifyTarget(dir.root);
            try cancel.check();
            const bytes = dir.readVersion(a, filename, version) catch |err| return if (err == error.FileNotFound) error.FileChanged else err;
            try cancel.check();
            const data = try Snapshot.parse(a, bytes);
            try self.verifyTarget(dir.root);
            const actual = try tree.lookup(dir.root.fd, filename) orelse return error.FileChanged;
            if (!dirs.Directory.sameVersion(version, actual)) return error.FileChanged;
            try cancel.check();
            return data;
        }
        fn worker(self: *Self, job: *Load) void {
            const result = self.snapshot(job.pool.allocator(), null, job.version, &job.cancel);
            self.gate.lock();
            defer self.gate.unlock();
            job.result = result;
            if (retain and !job.cancel.stopped() and !std.meta.isError(result)) self.last = (result catch unreachable).metadata;
            job.done = true;
            self.gate.wake();
        }
        fn discard(self: *Self) void {
            if (self.current) |*job| {
                if (job.readers == 0) {
                    job.pool.deinit();
                    self.current = null;
                } else if (retain) job.cancel.stop();
            }
        }
        // A provider-specific failure doesn't revoke other readers of the same file.
        pub fn forgetSecrets(self: *Self) void {
            self.gate.lock();
            defer self.gate.unlock();
            const job = if (self.current) |*v| v else return;
            if (job.readers == 0) self.discard() else job.forget = true;
        }
        pub fn invalidate(self: *Self) void {
            self.gate.lock();
            defer self.gate.unlock();
            self.generation +%= 1;
            if (retain) self.last = null;
            self.discard();
            self.gate.wake();
        }
        fn acquire(self: *Self, cancel: *const os.Cancel, force: bool) !?*Load {
            while (true) {
                try cancel.check();
                self.gate.lock();
                const generation = self.generation;
                self.gate.unlock();
                const observed = self.revision();
                self.gate.lock();
                defer self.gate.unlock();
                try cancel.check();
                // A slower stat must not evict a newer load installed while the gate was free.
                if (generation != self.generation) continue;
                const version = observed catch |err| {
                    // A revoked or unverifiable revision can still supply last-known labels, not secrets.
                    if (retain) self.discard();
                    return err;
                };
                const info = version orelse {
                    if (retain) self.last = null;
                    self.discard();
                    return null;
                };
                if (self.current) |*job| {
                    if (!job.cancel.stopped() and dirs.Directory.sameVersion(job.version, info) and (!job.done or (!force and !std.meta.isError(job.result)))) {
                        job.readers += 1;
                        return job;
                    }
                    if (job.readers != 0) {
                        while (generation == self.generation and self.current != null and self.current.?.readers != 0) try self.gate.waitCancellable(cancel);
                        continue;
                    }
                    job.pool.deinit();
                    self.current = null;
                }
                self.generation = try std.math.add(u64, self.generation, 1);
                self.current = .{ .version = info, .pool = std.heap.ArenaAllocator.init(self.gpa) };
                const job = &self.current.?;
                errdefer self.current = null;
                job.thread = try std.Thread.spawn(.{}, worker, .{ self, job });
                return job;
            }
        }
        fn release(self: *Self) void {
            self.gate.lock();
            defer self.gate.unlock();
            const job = &self.current.?;
            if (job.readers == 1) {
                if (!job.done) {
                    job.cancel.stop();
                    while (!job.done) self.gate.wait();
                }
                if (job.thread) |thread| thread.join();
                job.thread = null;
            }
            job.readers -= 1;
            if (job.readers != 0) return;
            if ((retain and job.forget) or job.cancel.stopped() or std.meta.isError(job.result)) {
                job.pool.deinit();
                self.current = null;
            }
            self.gate.wake();
        }
        pub fn borrow(self: *Self, cancel: *const os.Cancel, force: bool) !?Lease {
            const job = try self.acquire(cancel, force) orelse return null;
            errdefer self.release();
            self.gate.lock();
            defer self.gate.unlock();
            while (!job.done) try self.gate.waitCancellable(cancel);
            try cancel.check();
            if (job.cancel.stopped()) return error.FileChanged;
            return .{ .owner = self, .data = try job.result };
        }
    };
}
