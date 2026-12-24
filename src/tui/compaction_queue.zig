//! Owner-only intents. The session takes a copy only when delivery succeeds.
const std = @import("std");
const limits = @import("../limits.zig");
const ext = @import("../extensions.zig");
const Bytes = []const u8;
const Allocator = std.mem.Allocator;

pub const Intent = struct {
    text: Bytes,
    behavior: ext.Behavior,
    ticket: ext.Ticket,
};

pub const Queue = struct {
    items: std.ArrayList(Intent) = .empty,
    bytes: usize = 0,
    state: enum { idle, collecting, ready, starting, restore } = .idle,

    pub fn deinit(self: *Queue, gpa: Allocator) void {
        for (self.items.items) |item| gpa.free(item.text);
        self.items.deinit(gpa);
        self.* = .{};
    }
    pub fn begin(self: *Queue) void {
        if (self.state == .idle) self.state = .collecting;
    }
    pub fn add(self: *Queue, gpa: Allocator, item: Intent) !void {
        if (self.state != .collecting) return error.Busy;
        try limits.check(self.items.items.len, 1, limits.max.events);
        try limits.check(self.bytes, item.text.len, limits.max.queued_bytes);
        try self.items.ensureUnusedCapacity(gpa, 1);
        var owned = item;
        owned.text = try gpa.dupe(u8, item.text);
        self.items.appendAssumeCapacity(owned);
        self.bytes += item.text.len;
    }
    pub fn remove(self: *Queue, gpa: Allocator) void {
        const first = self.items.orderedRemove(0);
        self.bytes -= first.text.len;
        gpa.free(first.text);
        if (self.items.items.len == 0) self.state = .idle;
    }
    pub fn hold(self: *Queue) void {
        self.state = if (self.items.items.len == 0) .idle else .restore;
    }
    pub fn finish(self: *Queue, retry: bool, gpa: Allocator, owner: anytype) !void {
        if (self.state != .collecting) return;
        self.state = if (self.items.items.len == 0) .idle else .ready;
        if (retry) try self.drain(gpa, owner, true);
    }
    pub fn drain(self: *Queue, gpa: Allocator, owner: anytype, retry: bool) !void {
        if (self.state != .ready) return;
        errdefer self.hold();
        while (self.items.items.len != 0) {
            const accepted = try owner.deliver(self.items.items[0], retry);
            if (accepted and !retry) {
                self.state = .starting;
                return;
            }
            self.remove(gpa);
        }
    }
    pub fn committed(self: *Queue, gpa: Allocator, owner: anytype) !void {
        if (self.state != .starting) return;
        self.state = .ready;
        self.remove(gpa);
        try self.drain(gpa, owner, true);
    }
};

test "commands are consumed once, first prompt keeps its mode and only an unaccepted suffix returns" {
    const t = std.testing;
    const Host = struct {
        commands: usize = 0,
        starts: usize = 0,
        pub fn deliver(self: *@This(), item: Intent, running: bool) !bool {
            if (item.text[0] == '/') {
                self.commands += 1;
                return false;
            }
            if (item.behavior == .steer) {
                try t.expect(running);
                return error.Busy;
            }
            if (!running) self.starts += 1;
            return true;
        }
    };
    for ([_]bool{ false, true }) |retry| {
        var host: Host = .{};
        var q: Queue = .{};
        defer q.deinit(t.allocator);
        q.begin();
        for ([_]Bytes{ "/command", "first", "later" }, 0..) |text, i| {
            try q.add(t.allocator, .{ .text = text, .ticket = @splat(1), .behavior = if (i == 1) .followUp else .steer });
        }
        if (retry) {
            try t.expectError(error.Busy, q.finish(true, t.allocator, &host));
        } else {
            try q.finish(false, t.allocator, &host);
            try t.expectEqual(0, host.commands);
            try q.drain(t.allocator, &host, false);
            try t.expect(q.state == .starting);
            try t.expectError(error.Busy, q.committed(t.allocator, &host));
        }
        try q.drain(t.allocator, &host, false);
        try t.expect(host.commands == 1 and host.starts == @as(usize, @intFromBool(!retry)));
        try t.expect(q.state == .restore and q.items.items.len == 1);
        try t.expectEqualStrings("later", q.items.items[0].text);
    }
}
