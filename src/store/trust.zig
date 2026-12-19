//! Project resources, not tool permissions. Pi core/{project-trust,trust-manager}.ts (MIT, Earendil Inc.).
const std = @import("std");
const document = @import("document.zig");
const Location = @import("directory.zig").Location;
const Allocator = std.mem.Allocator;
const Bytes = []const u8;

pub const Policy = enum { ask, always, never };
pub const Decision = struct { allow: ?bool = null, remember: bool = false };
pub const Handler = struct {
    ctx: *anyopaque,
    decide: *const fn (*anyopaque, Bytes) anyerror!Decision,
};

fn validate(data: std.json.Value) !void {
    for (data.object.keys(), data.object.values()) |path, v| {
        if (!std.fs.path.isAbsolute(path) or std.mem.findScalar(u8, path, 0) != null or (v != .bool and v != .null)) return error.InvalidTrustStore;
    }
}

pub fn saved(a: Allocator, user: ?Location, cwd: Bytes) !?bool {
    const data = try document.load(a, user, "trust.json");
    try validate(data);
    var current: ?Bytes = cwd;
    while (current) |name| : (current = std.fs.path.dirname(name)) {
        if (data.object.get(name)) |val| if (val == .bool) return val.bool;
    }
    return null;
}

pub fn put(a: Allocator, user: ?Location, cwd: Bytes, value: ?bool) !void {
    const location = user orelse return error.NoUserState;
    if (location.project) return error.InvalidTrustStore;
    var edit = try document.Edit.begin(a, location, "trust.json");
    defer edit.close();
    try validate(edit.data);
    if (value) |allow| try edit.data.object.put(a, cwd, .{ .bool = allow }) else _ = edit.data.object.orderedRemove(cwd);
    try edit.save(a);
}

pub const Options = struct {
    explicit: ?bool = null,
    policy: Policy = .ask,
    needs_trust: bool,
    handlers: []const Handler = &.{},
    ui: ?Handler = null,
};

fn accept(a: Allocator, user: ?Location, cwd: Bytes, decision: Decision) !bool {
    const allow = decision.allow orelse return false;
    if (decision.remember) try put(a, user, cwd, allow);
    return allow;
}

pub fn resolve(a: Allocator, user: ?Location, cwd: Bytes, opts: Options) !bool {
    if (opts.explicit) |allow| return allow;
    if (!opts.needs_trust) return try saved(a, user, cwd) orelse true;
    for (opts.handlers) |h| {
        const vote = try h.decide(h.ctx, cwd);
        if (vote.allow != null) return accept(a, user, cwd, vote);
    }
    if (try saved(a, user, cwd)) |allow| return allow;
    return switch (opts.policy) {
        .always => true,
        .never => false,
        .ask => if (opts.ui) |ui| accept(a, user, cwd, try ui.decide(ui.ctx, cwd)) else false,
    };
}

test "trust votes are ordered and distinct from remembered parent decisions and cancellation" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var pool = std.heap.ArenaAllocator.init(t.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const tmp_path = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    // Use a private, separate project fixture; the store's project flag is never writable by a vote.
    const Probe = struct {
        loads: usize = 0,
        votes: usize = 0,
        fn vote(p: *anyopaque, _: Bytes) !Decision {
            const self: *@This() = @ptrCast(@alignCast(p));
            self.votes += 1;
            return switch (self.votes) {
                1 => .{},
                2 => .{ .allow = true },
                else => .{ .allow = false },
            };
        }
        fn cancel(_: *anyopaque, _: Bytes) !Decision {
            return .{ .remember = true };
        }
    };
    var probe: Probe = .{};
    const handler: Handler = .{ .ctx = &probe, .decide = Probe.vote };
    const handlers = [_]Handler{ handler, handler, handler };
    if (try resolve(a, null, tmp_path, .{ .needs_trust = true, .handlers = &handlers, .explicit = false })) probe.loads += 1;
    try t.expectEqual(0, probe.votes);
    try t.expectEqual(0, probe.loads);
    try t.expect(!try resolve(a, null, tmp_path, .{ .needs_trust = true }));
    try t.expect(!try resolve(a, null, tmp_path, .{ .needs_trust = true, .ui = .{ .ctx = &probe, .decide = Probe.cancel } }));
    if (try resolve(a, null, tmp_path, .{ .needs_trust = true, .handlers = &handlers })) probe.loads += 1;
    try t.expectEqual(2, probe.votes);
    try t.expectEqual(1, probe.loads);
    try t.expect(!try resolve(a, null, tmp_path, .{ .needs_trust = true, .handlers = &handlers }));
    try t.expectEqual(3, probe.votes);
}
