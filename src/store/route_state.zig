//! Router state is branch metadata, not a message or a retry queue.
//! Pi core/virtual-models.ts:getVirtualModelState (MIT, Earendil Inc.).
const std = @import("std");
const os = @import("../platform.zig");
const Session = @import("../session.zig").Session;
const msg = @import("../protocol/message.zig");
const wire = @import("../protocol/wire.zig");
const limits = @import("../limits.zig");
const memory = @import("memory.zig");
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
pub const tag = "rho.virtual-model-state";
const maximum = 16 * 1024;

pub fn latest(s: *Session, a: Allocator) !?wire.Raw {
    if (s.journal) |j| {
        try j.check();
        var index = j.index.leaf();
        var budget: usize = limits.max.history;
        while (index) |i| {
            try s.cancel.check();
            const node = j.index.nodes.items[i];
            index = node.parent;
            if (node.kind != .custom) continue;
            try limits.check(0, node.len, budget);
            budget -= node.len;
            var temp = std.heap.ArenaAllocator.init(s.gpa);
            defer temp.deinit();
            const raw = try node.raw(temp.allocator(), j.source());
            const row = try wire.parseLimited(temp.allocator(), raw, limits.max.record);
            if (!std.mem.eql(u8, (wire.str(row, "customType") catch null) orelse "", tag)) continue;
            const Record = struct { data: struct { provider: Bytes, modelId: Bytes, state: wire.Span } };
            const saved = std.json.parseFromSliceLeaky(Record, temp.allocator(), raw, .{ .ignore_unknown_fields = true }) catch |err| return if (err == error.OutOfMemory) err else error.InvalidRouteState;
            if (!std.mem.eql(u8, saved.data.provider, s.model.provider) or !std.mem.eql(u8, saved.data.modelId, s.model.id)) continue;
            if (saved.data.state.bytes.len > maximum) return error.InvalidRouteState;
            return .{ .bytes = try a.dupe(u8, saved.data.state.bytes) };
        }
    } else {
        var cursor = std.mem.reverseIterator(s.history.entries.items);
        while (cursor.next()) |entry| {
            if (entry.memory != .route_state) continue;
            const m = entry.message;
            if (std.mem.eql(u8, m.provider.?, s.model.provider) and std.mem.eql(u8, m.model.?, s.model.id)) return m.details;
        }
    }
    return null;
}

fn memoryRow(s: *const Session, value: wire.Raw) msg.Message {
    return .{ .role = .custom, .timestamp = os.nowMs(.REALTIME), .provider = s.model.provider, .model = s.model.id, .details = value };
}

/// The router runs after input commits. Reserve one possible state, not one per input.
pub fn reservation(s: *const Session, batch: []const msg.Message) !usize {
    if (!s.model.virtual or s.journal != null) return 0;
    for (batch) |m| if (m.role != .system) {
        var sample: [maximum]u8 = @splat(' ');
        sample[0] = '0';
        return msg.Entry.ownedSize(s.gpa, memoryRow(s, .{ .bytes = &sample }));
    };
    return 0;
}

/// Only the pre-journal case defers publication, borrowing data until the assistant commits.
pub fn update(s: *Session, a: Allocator, prior: ?wire.Raw, proposed: wire.Raw) !?wire.Raw {
    _ = wire.parseLimited(a, proposed.bytes, maximum) catch |err| return if (err == error.OutOfMemory) err else error.InvalidRouteState;
    const value = wire.Raw{ .bytes = std.mem.trim(u8, try wire.encode(a, proposed), &std.ascii.whitespace) };
    if (prior != null and std.mem.eql(u8, prior.?.bytes, value.bytes)) return null;
    const data = wire.Raw{ .bytes = try wire.encode(a, .{ .provider = s.model.provider, .modelId = s.model.id, .state = value }) };
    // Reserve nesting for the custom entry and its protocol envelope before the first mutation.
    wire.validate(a, try wire.encode(a, .{ .entry = .{ .data = data } }), limits.max.frame) catch |err| return if (err == error.OutOfMemory) err else error.InvalidRouteState;
    const saved = blk: {
        s.commits.lock();
        defer s.commits.unlock();
        try s.cancel.check();
        if (s.journal) |j| {
            if (j.file == null) {
                try j.requireBatch(s.model, s.title, s.history.entries.items.len + 2);
                return data;
            }
            break :blk try j.appendRouteState(a, data, &s.cancel);
        }
        const n = s.history.entries.items.len;
        _ = s.history.append(s.gpa, memoryRow(s, value)) catch |err| return if (err == error.LimitExceeded) error.HistoryLimitExceeded else err;
        errdefer s.history.undoAppend();
        const entry = &s.history.entries.items[n];
        entry.source = n;
        entry.memory = .route_state;
        const raw = try memory.change(a, s.history.entries.items, s.memory_id, n);
        try s.cancel.check();
        s.history.hide(n);
        break :blk raw;
    };
    try s.sink.emit(.{ .type = .entry_appended, .entry = .{ .route_state = saved } });
    return null;
}
