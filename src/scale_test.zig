//! Algorithmic counters; wall-clock and RSS are measured separately by the process benchmark.
const std = @import("std");
const t = std.testing;
const chat = @import("providers/chat.zig");
const events = @import("protocol/events.zig");
const wire = @import("protocol/wire.zig");

const Totals = struct {
    received: usize = 0,
    assembly_copies: usize = 0,
    wire_bytes: usize = 0,
    allocated: usize = 0,
    allocations: usize = 0,

    fn observe(p: *anyopaque, event: events.Event) !void {
        const self: *Totals = @ptrCast(@alignCast(p));
        const data = try wire.encode(t.allocator, event);
        defer t.allocator.free(data);
        self.wire_bytes += data.len + 1;
    }
};

fn measure(n: usize) !Totals {
    // Disable backing allocator resizing; count actual relocations inside the arena.
    var meter = std.testing.FailingAllocator.init(t.allocator, .{ .resize_fail_index = 0 });
    const a = meter.allocator();
    var pool = std.heap.ArenaAllocator.init(a);
    defer pool.deinit();
    var totals: Totals = .{};
    var decoder = chat.Decoder.init(pool.allocator(), a, .{ .listeners = &.{.{ .ctx = &totals, .notify = Totals.observe }} }, .{ .id = "sample" });
    defer decoder.deinit();
    const fragment = "data: {\"choices\":[{\"delta\":{\"content\":\"0123456789abcdef\"}}]}\n\n";
    var address: usize = 0;
    for (0..n) |i| {
        try decoder.feed(fragment);
        const value = decoder.blocks.items[0].text;
        try t.expectEqual(16 * (i + 1), value.len);
        if (@intFromPtr(value.ptr) != address) totals.assembly_copies += i * 16;
        address = @intFromPtr(value.ptr);
        totals.assembly_copies += 16;
    }
    try decoder.feed("data: {\"choices\":[{\"finish_reason\":\"stop\"}]}");
    const m = try decoder.finish();
    try t.expectEqual(16 * n, m.content[0].text.len);
    totals.received = decoder.bytes;
    totals.allocated = meter.allocated_bytes;
    totals.allocations = meter.allocations;
    return totals;
}

test "1x/2x/4x SSE input: cumulative delta output, assembly and allocation remain linear" {
    var last: ?Totals = null;
    for ([_]usize{ 128, 256, 512 }) |n| {
        const total = try measure(n);
        if (std.c.getenv("RHO_STREAM_STATS") != null) {
            const line = try wire.encode(t.allocator, .{ .fragments = n, .counters = total });
            defer t.allocator.free(line);
            std.debug.print("RHO_METRIC {s}\n", .{line});
        }
        if (last) |prev| {
            try t.expect(total.received <= 2 * prev.received);
            try t.expect(total.wire_bytes <= 2 * prev.wire_bytes);
            try t.expect(total.allocated < 3 * prev.allocated);
            try t.expect(total.allocations < 3 * prev.allocations);
        }
        try t.expect(total.assembly_copies < 5 * n * 16);
        last = total;
    }
}
