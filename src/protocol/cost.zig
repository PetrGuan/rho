//! Best available total, never the sum of a bill and its own line items.
//! Pi ai/src/utils/openrouter-cost.ts and coding-agent/src/core/usage-totals.ts (MIT, Earendil Inc.).
const std = @import("std");
const wire = @import("wire.zig");
const Value = std.json.Value;
const components = .{ "input", "output", "cacheRead", "cacheWrite" };

fn valid(n: f64) bool {
    return std.math.isFinite(n) and n >= 0;
}
fn amount(value: Value) ?f64 {
    const n: f64 = switch (value) {
        .integer => @floatFromInt(value.integer),
        .float => value.float,
        else => return null,
    };
    return if (valid(n)) n else null;
}
fn add(x: ?f64, y: ?f64) ?f64 {
    const n = (x orelse return null) + (y orelse return null);
    return if (std.math.isFinite(n)) n else null;
}

pub const Cost = struct {
    input: ?f64 = null,
    output: ?f64 = null,
    cacheRead: ?f64 = null,
    cacheWrite: ?f64 = null,
    total: f64,
    totalFromProvider: ?bool = null,

    pub fn parse(value: Value) ?Cost {
        var cost = Cost{ .total = amount(wire.field(value, "total") orelse return null) orelse return null };
        inline for (components) |key| {
            if (wire.field(value, key)) |v| @field(cost, key) = amount(v);
        }
        if (wire.field(value, "totalFromProvider")) |source| {
            if (source == .bool) cost.totalFromProvider = source.bool;
        }
        return cost;
    }
    pub fn checked(self: Cost) ?Cost {
        if (!valid(self.total)) return null;
        inline for (components) |key| {
            if (@field(self, key)) |n| if (!valid(n)) return null;
        }
        return self;
    }
    pub fn combine(left: Cost, right: Cost) ?Cost {
        if (left.checked() == null or right.checked() == null) return null;
        var result = Cost{ .total = add(left.total, right.total) orelse return null, .totalFromProvider = left.totalFromProvider == true and right.totalFromProvider == true };
        inline for (components) |key| @field(result, key) = add(@field(left, key), @field(right, key));
        return result;
    }
    // Only the explicit accounting contract is a bill. Never infer it from a model name.
    pub fn reported(raw: Value) ?Cost {
        const charged = amount(wire.field(raw, "cost") orelse return null) orelse return null;
        const byok = wire.field(raw, "is_byok") orelse return null;
        if (byok != .bool) return null;
        var result = Cost{ .total = charged, .totalFromProvider = true };
        if (!byok.bool) return result;
        const details = wire.field(raw, "cost_details") orelse return null;
        const total = wire.field(details, "upstream_inference_cost") orelse return null;
        const upstream = if (total != .null) amount(total) else add(
            amount(wire.field(details, "upstream_inference_prompt_cost") orelse return null),
            amount(wire.field(details, "upstream_inference_completions_cost") orelse return null),
        );
        result.total = add(charged, upstream) orelse return null;
        return result;
    }
};

test "a billed zero is known, BYOK uses one upstream total, a mixed sum is not a bill" {
    const t = std.testing;
    var pool = std.heap.ArenaAllocator.init(t.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const billed = Cost.reported(try wire.parse(a,
        \\{"cost":1,"is_byok":true,"cost_details":{"upstream_inference_cost":null,"upstream_inference_prompt_cost":2,"upstream_inference_completions_cost":3,"server_tool_cost":1}}
    )).?;
    try t.expectEqual(6, billed.total);
    try t.expect(billed.totalFromProvider == true);
    const free = Cost.reported(try wire.parse(a, "{\"cost\":0,\"is_byok\":false}")).?;
    try t.expectEqual(0, free.total);
    try t.expect(billed.combine(free).?.totalFromProvider == true);
    try t.expect(billed.combine(.{ .total = 2 }).?.totalFromProvider == false);
    const huge = Cost{ .total = std.math.floatMax(f64) };
    try t.expect(huge.combine(huge) == null);
    try t.expect(billed.combine(.{ .total = -1 }) == null);
    try t.expect(billed.combine(.{ .total = 1, .input = std.math.nan(f64) }) == null);
    for ([_][]const u8{
        \\{"cost":1,"is_byok":true,"cost_details":{"upstream_inference_cost":null,"upstream_inference_prompt_cost":2}}
        ,
        \\{"cost":1,"is_byok":true,"cost_details":{"upstream_inference_cost":-1}}
        ,
        \\{"cost":null,"is_byok":false}
        ,
        \\{"cost":1e999,"is_byok":false}
        ,
        \\{"cost":"1","is_byok":false}
        ,
        \\{"cost":1,"is_byok":"false"}
        ,
        \\{"cost":1}
        ,
    }) |data| try t.expect(Cost.reported(try wire.parse(a, data)) == null);
}
