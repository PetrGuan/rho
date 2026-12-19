//! Cache reuse is an estimate derived while scanning raw usage, not another charge.
//! Pi coding-agent/src/core/cache-stats.ts (MIT, Earendil Inc.).
const std = @import("std");
const Usage = @import("protocol/message.zig").Usage;
const Value = std.json.Value;
const cap = std.math.maxInt(i64);

const Previous = struct {
    prompt: u64,
    model: ?usize,
    timestamp: ?i64,
    reported: bool,
    capped: bool,
};
const Miss = struct {
    missedTokens: u64,
    missedCost: Value,
    idleMs: ?i64,
    modelChanged: ?bool,
};
pub const Totals = struct {
    missedTokens: u64 = 0,
    missedCost: Value = .{ .float = 0 },
    missCount: usize = 0,
    overflowed: ?bool = null,
    lastMiss: ?Miss = null,
};

// No catalog fallback: a total price does not tell us the cache-read rate.
fn extra(u: Usage, missed: u64) Value {
    const cost = u.cost orelse return .null;
    const paid = u.input +| u.cacheWrite;
    if (paid == 0 or u.cacheRead == 0) return .null;
    const input = if (u.input == 0) 0 else cost.input orelse return .null;
    const write = if (u.cacheWrite == 0) 0 else cost.cacheWrite orelse return .null;
    const paid_rate = (input + write) / @as(f64, @floatFromInt(paid));
    const hit_rate = (cost.cacheRead orelse return .null) / @as(f64, @floatFromInt(u.cacheRead));
    const amount = @as(f64, @floatFromInt(missed)) * @max(0, paid_rate - hit_rate);
    return if (std.math.isFinite(amount)) .{ .float = amount } else .null;
}

pub const Scan = struct {
    previous: ?Previous = null,
    totals: Totals = .{},

    pub fn reset(self: *Scan) void {
        self.previous = null;
    }
    pub fn observe(self: *Scan, u: Usage, model: ?usize, timestamp: ?i64, warm: bool) void {
        const prompt = u.input +| u.cacheRead +| u.cacheWrite;
        if (prompt == 0) return;
        const prior = self.previous;
        // A successful refresh alone is not proof that a local relay supports caching.
        const reported = u.cacheRead != 0 or u.cacheWrite != 0 or (prior != null and prior.?.reported);
        const capped = u.overflowed == true or prompt > cap;
        self.previous = .{ .prompt = prompt, .model = model, .timestamp = timestamp, .reported = reported, .capped = capped };
        if (warm or !reported) return;
        const prev = prior orelse return;
        const missed = @min(prev.prompt, prompt) -| u.cacheRead;
        if (missed <= 1024) return;
        const price = if (capped or prev.capped) Value.null else extra(u, missed);
        const total = &self.totals;
        total.missCount += 1;
        if (capped or prev.capped or missed > cap - total.missedTokens) total.overflowed = true;
        total.missedTokens = @min(cap, total.missedTokens +| missed);
        if (price == .float and total.missedCost == .float and std.math.isFinite(total.missedCost.float + price.float)) {
            total.missedCost.float += price.float;
        } else total.missedCost = .null;
        total.lastMiss = .{
            .missedTokens = @min(missed, cap),
            .missedCost = price,
            .idleMs = if (timestamp != null and prev.timestamp != null) @max(0, timestamp.? -| prev.timestamp.?) else null,
            .modelChanged = if (model != null and prev.model != null) model != prev.model else null,
        };
    }
};

test "noise, refresh identity, overlapping prompt counts and unknown rates" {
    const t = std.testing;
    var scan: Scan = .{};
    scan.observe(.{ .input = 2000 }, 0, 0, false);
    scan.observe(.{ .input = 2000 }, 0, 1, false);
    scan.observe(.{ .cacheRead = 10000 }, 1, 10, true);
    scan.observe(.{ .cacheRead = 8976, .input = 1024 }, 1, 11, false);
    try t.expectEqual(0, scan.totals.missCount);
    scan.observe(.{ .input = 1025, .cacheRead = 1, .cost = .{ .input = 2, .cacheRead = 0, .total = 2 } }, 1, 2, false);
    try t.expectEqual(1025, scan.totals.missedTokens);
    try t.expectEqual(2, scan.totals.missedCost.float);
    try t.expectEqual(0, scan.totals.lastMiss.?.idleMs.?);
    try t.expect(scan.totals.lastMiss.?.modelChanged == false);
    scan.observe(.{ .input = 2000 }, 2, 100, false);
    try t.expectEqual(2051, scan.totals.missedTokens);
    try t.expect(scan.totals.missedCost == .null and scan.totals.lastMiss.?.modelChanged == true);
    scan.reset();
    scan.observe(.{ .cacheWrite = cap }, 2, null, false);
    scan.observe(.{ .input = cap }, null, null, false);
    try t.expectEqual(cap, scan.totals.missedTokens);
    try t.expect(scan.totals.overflowed == true and scan.totals.lastMiss.?.modelChanged == null);
}
