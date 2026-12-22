//! A claimed prefix stays in place until commit. Pi agent/src/agent.ts (MIT, Earendil Inc.).
const std = @import("std");
const wire = @import("protocol/wire.zig");
const msg = @import("protocol/message.zig");
const limits = @import("limits.zig");
const Allocator = std.mem.Allocator;
const Bytes = []const u8;

pub const Queue = struct {
    const Item = struct { pool: std.heap.ArenaAllocator, message: msg.Message, cost: wire.Cost };
    mode: enum { one, all } = .one,
    items: std.ArrayList(Item) = .empty,
    bytes: usize = 0,
    cost: wire.Cost = .{},
    claimed: usize = 0,

    pub fn available(self: *const Queue) []const Item {
        return self.items.items[self.claimed..];
    }
    pub fn drop(self: *Queue, item: Item) void {
        self.cost.bytes -= item.cost.bytes;
        self.cost.tokens -= item.cost.tokens;
        self.bytes -= item.pool.queryCapacity() + @sizeOf(msg.Entry);
        item.pool.deinit();
    }
    pub fn clearPending(self: *Queue) void {
        while (self.items.items.len > self.claimed) self.drop(self.items.pop().?);
    }
    pub fn clear(self: *Queue, gpa: Allocator) void {
        for (self.items.items) |item| item.pool.deinit();
        self.items.deinit(gpa);
        self.* = .{ .mode = self.mode };
    }
    pub fn checkBytes(self: *const Queue, item: *const msg.Entry) !usize {
        const bytes = item.pool.queryCapacity() + @sizeOf(msg.Entry);
        try limits.check(self.bytes, bytes, limits.max.queued_bytes);
        return bytes;
    }
    pub fn add(self: *Queue, gpa: Allocator, m: msg.Message, cost: wire.Cost) !void {
        try limits.check(self.items.items.len, 1, limits.max.events);
        const item = try msg.Entry.init(gpa, m);
        errdefer item.pool.deinit();
        const bytes = try self.checkBytes(&item);
        try self.items.append(gpa, .{ .pool = item.pool, .message = item.message, .cost = cost });
        self.bytes += bytes;
        self.cost.bytes += cost.bytes;
        self.cost.tokens += cost.tokens;
    }
    pub fn text(m: msg.Message) Bytes {
        for (m.content) |part| if (part == .text) return part.text;
        return "";
    }
    pub fn texts(self: *const Queue, a: Allocator) ![]const Bytes {
        const items = try a.alloc(Bytes, self.available().len);
        for (self.available(), items) |item, *dest| dest.* = try a.dupe(u8, text(item.message));
        return items;
    }
    pub fn select(self: *const Queue, arena: Allocator, out: *std.ArrayList(msg.Message), maximum: usize) !void {
        const items = self.available();
        const n = @min(items.len, if (self.mode == .all) maximum else @min(1, maximum));
        for (items[0..n]) |item| try out.append(arena, try item.message.owned(arena));
    }
};
