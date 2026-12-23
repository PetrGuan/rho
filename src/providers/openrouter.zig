//! Offline OpenRouter catalog overlays and response metadata.
//! Pi ai/src/{providers/openrouter-user-models,utils/openrouter-finish-reason}.ts (MIT, Earendil Inc.).
const std = @import("std");
const catalog = @import("account_catalog.zig");
const common = @import("replay_common.zig");
const msg = @import("../protocol/message.zig");
const wire = @import("../protocol/wire.zig");
const limits = @import("../limits.zig");
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
const Value = std.json.Value;
pub const Model = catalog.Model;
pub const Rates = catalog.Rates;
pub const Tier = catalog.Tier;

pub fn matches(provider: Bytes, base_url: ?Bytes) bool {
    if (common.eq(provider, "openrouter")) return true;
    const uri = std.Uri.parse(base_url orelse return false) catch return false;
    if (!std.ascii.eqlIgnoreCase(uri.scheme, "https") or uri.user != null or uri.password != null) return false;
    const host = switch (uri.host orelse return false) {
        inline else => |s| s,
    };
    return std.ascii.eqlIgnoreCase(host, "openrouter.ai") or std.ascii.endsWithIgnoreCase(host, ".openrouter.ai");
}

pub fn userModelsUrl(a: Allocator, base_url: Bytes) !Bytes {
    return a.print("{s}/models/user", .{try catalog.baseUrl(base_url)});
}
fn amount(v: Value, field: Bytes, fallback: f64) f64 {
    const s = (wire.str(v, field) catch null) orelse return fallback;
    if (s.len == 0 or s.len > 128) return fallback;
    for (s) |ch| switch (ch) {
        '0'...'9', '.', 'e', 'E', '+', '-' => {},
        else => return fallback,
    };
    const n = std.fmt.parseFloat(f64, s) catch return fallback;
    if (n < 0 or !std.math.isFinite(n * 1e12)) return fallback;
    return @round(n * 1e12) / 1e6;
}
fn rates(v: Value, fallback: Rates) Rates {
    return .{
        .input = amount(v, "prompt", fallback.input),
        .output = amount(v, "completion", fallback.output),
        .cacheRead = amount(v, "input_cache_read", fallback.cacheRead),
        .cacheWrite = amount(v, "input_cache_write", fallback.cacheWrite),
    };
}
fn positive(row: Value, name: Bytes) ?u64 {
    const n = (wire.number(row, name) catch null) orelse return null;
    return if (n > 0 and n <= std.math.maxInt(u53)) n else null;
}
fn apply(a: Allocator, base: Model, entry: Value) !Model {
    var model = base;
    const provider = wire.field(entry, "top_provider") orelse Value.null;
    model.contextWindow = positive(provider, "context_length") orelse positive(entry, "context_length") orelse base.contextWindow;
    model.maxTokens = positive(provider, "max_completion_tokens") orelse base.maxTokens;
    const pricing = wire.field(entry, "pricing") orelse return model;
    if (pricing == .null) return model;
    if (pricing != .object) return error.InvalidModelPricing;
    model.cost = rates(pricing, base.cost);
    const overrides = wire.field(pricing, "overrides") orelse return model;
    if (overrides != .array or overrides.array.items.len > 128) return error.InvalidModelPricing;
    var tiers: std.ArrayList(Tier) = .empty;
    for (overrides.array.items) |row| {
        if (wire.field(row, "utc_start") != null or wire.field(row, "utc_end") != null or wire.field(row, "utc_days") != null) continue;
        const threshold = try wire.number(row, "min_prompt_tokens") orelse continue;
        try tiers.append(a, .{ .inputTokensAbove = threshold, .rates = rates(row, model.cost) });
    }
    model.tiers = tiers.items;
    return model;
}

/// The host owns the account-specific HTTP request. No endpoint or credentials are read here.
pub fn personalize(a: Allocator, models: []const Model, status: u16, body: Bytes) ![]const Model {
    if (status == 401 or status == 403 or status == 404) return models;
    if (status < 200 or status >= 300) return error.CatalogRequestFailed;
    try limits.check(0, models.len, 4096);
    var allowed: std.StringHashMapUnmanaged(Value) = .empty;
    for (try catalog.rows(a, body)) |row| {
        const id = catalog.id(row) orelse continue;
        try allowed.put(a, id, row);
    }
    var result: std.ArrayList(Model) = .empty;
    for (models) |model| {
        const next = if (model.type == .chat) try apply(a, model, allowed.get(model.id) orelse continue) else model;
        try result.append(a, next);
    }
    return result.items;
}

pub fn applyBill(usage: *msg.Usage, accounting: Value) void {
    const bill = msg.Cost.reported(accounting) orelse return;
    if (usage.cost) |*cost| {
        cost.total = bill.total;
        cost.totalFromProvider = true;
    } else usage.cost = bill;
}

pub fn finish(a: Allocator, message: *msg.Message, normalized: Bytes, native: Bytes) !void {
    if (native.len == 0) return;
    if (!common.eq(normalized, native)) {
        message.rawStopReason = try a.print("{s}.{s}", .{ normalized, native });
        if (message.stopReason == .@"error") if (message.errorMessage) |detail| {
            message.errorMessage = try a.print("{s} (native_finish_reason: {s})", .{ detail, native });
        };
    }
    if (message.stopReason != .stop or !std.ascii.eqlIgnoreCase(native, "malformed_response")) return;
    for (message.content) |block| {
        if (block == .call) return;
        if (block.visibleText()) |s| if (try common.nonblank(s)) return;
    }
    message.errorMessage = try a.print("OpenRouter returned an empty response (native_finish_reason: {s})", .{native});
    message.stopReason = .@"error";
}

test "personalize only chat rows and leave absent limits and rejected catalogs intact" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const original = [_]Model{
        .{ .id = "a", .api = "openai-completions", .contextWindow = 100, .maxTokens = 25 },
        .{ .id = "b", .api = "openai-completions", .contextWindow = 200, .maxTokens = 50, .cost = .{ .input = 1, .output = 15, .cacheRead = 2, .cacheWrite = 3 }, .tiers = &.{.{ .inputTokensAbove = 128, .rates = .{ .input = 6 } }} },
        .{ .id = "hidden", .api = "openai-completions" },
        .{ .id = "hidden", .type = .classifier, .api = "openai-decisions" },
        .{ .id = "hidden", .type = .image, .api = "openrouter-images" },
    };
    const body =
        \\{"data":[{"id":"a","context_length":1000000,"top_provider":{"context_length":262144,"max_completion_tokens":32768},
        \\"pricing":{"prompt":"0.000003","completion":"0.000015","overrides":[{"min_prompt_tokens":256,"prompt":"0.000004"},{"min_prompt_tokens":1,"utc_start":4}]}},
        \\{"id":"b","context_length":0,"top_provider":{"max_completion_tokens":null},"pricing":{"prompt":"-1","completion":"1e999","input_cache_read":"0"}}]}
    ;
    const result = try personalize(a, &original, 200, body);
    try t.expectEqual(4, result.len);
    try t.expect(result[0].contextWindow == 262144 and result[0].maxTokens == 32768 and original[0].contextWindow == 100);
    try t.expect(result[0].cost.input == 3 and result[0].cost.output == 15);
    try t.expect(result[0].tiers.len == 1 and result[0].tiers[0].rates.input == 4 and result[0].tiers[0].rates.output == 15);
    try t.expect(result[1].contextWindow == 200 and result[1].maxTokens == 50);
    try t.expectEqual(Rates{ .input = 1, .output = 15, .cacheRead = 0, .cacheWrite = 3 }, result[1].cost);
    try t.expectEqualSlices(Tier, original[1].tiers, result[1].tiers);
    try t.expect(result[2].type == .classifier and result[3].type == .image);
    for ([_]u16{ 401, 403, 404 }) |status| try t.expect((try personalize(a, &original, status, "")).ptr == original[0..].ptr);
    try t.expectEqualStrings("https://us.example.invalid/api/v1/models/user", try userModelsUrl(a, "https://us.example.invalid/api/v1///"));
}

test "reported totals supersede estimates only for complete, valid accounting" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    for ([_]Bytes{
        \\{"cost":0,"is_byok":false}
        ,
        \\{"cost":1,"is_byok":true,"cost_details":{"upstream_inference_cost":2,"server_tool_cost":1,"upstream_inference_prompt_cost":7,"upstream_inference_completions_cost":8}}
        ,
        \\{"cost":1,"is_byok":true,"cost_details":{"upstream_inference_cost":null,"upstream_inference_prompt_cost":2,"upstream_inference_completions_cost":3}}
        ,
        \\{"cost":1,"is_byok":true,"cost_details":{"upstream_inference_prompt_cost":2,"upstream_inference_completions_cost":3}}
        ,
        \\{"cost":1,"is_byok":true,"cost_details":{"upstream_inference_cost":-1}}
        ,
        \\{"cost":1e999,"is_byok":false}
        ,
    }, 0..) |data, i| {
        var usage: msg.Usage = .{ .cost = .{ .total = 42, .input = 4 } };
        applyBill(&usage, try wire.parse(arena.allocator(), data));
        try t.expectEqual(([_]f64{ 0, 3, 6, 42, 42, 42 })[i], usage.cost.?.total);
        try t.expect(usage.cost.?.input == 4 and (usage.cost.?.totalFromProvider == true) == (i < 3));
    }
}

test "only OpenRouter streams interpret native stops and tail charges" {
    const t = std.testing;
    const chat = @import("chat.zig");
    var pool = std.heap.ArenaAllocator.init(t.allocator);
    defer pool.deinit();
    for ([_]chat.Model{
        .{ .id = "m", .provider = "openrouter" },
        .{ .id = "m", .provider = "regional", .base_url = "https://us.openrouter.ai/api/v1" },
        .{ .id = "openrouter/m", .provider = "other", .base_url = "https://openrouter.ai.example.invalid/" },
    }, 0..) |model, i| {
        var d = chat.Decoder.init(pool.allocator(), t.allocator, .{}, model);
        defer d.deinit();
        try d.feed(
            \\data: {"choices":[{"delta":{"reasoning":"thinking","content":" "},"finish_reason":"stop","native_finish_reason":"MALFORMED_RESPONSE"}]}
            \\
            \\data: {"choices":[],"usage":{"total_tokens":7,"cost":1,"is_byok":true,"cost_details":{"upstream_inference_cost":2}}}
        );
        const m = try d.finish();
        if (i == 2) {
            try t.expect(m.stopReason == .stop and m.usage.?.cost == null);
            try t.expectEqualStrings("stop", m.rawStopReason.?);
        } else {
            try t.expect(m.stopReason == .@"error" and m.usage.?.cost.?.total == 3);
            try t.expectEqualStrings("stop.MALFORMED_RESPONSE", m.rawStopReason.?);
        }
    }
    var d = chat.Decoder.init(pool.allocator(), t.allocator, .{}, .{ .id = "m", .provider = "openrouter" });
    defer d.deinit();
    try d.feed(
        \\data: {"choices":[{"delta":{"content":"answer"},"finish_reason":"stop","native_finish_reason":"MALFORMED_RESPONSE"}]}
    );
    try t.expect((try d.finish()).stopReason == .stop);
}

test "a changing meter withdraws only the reported total and provider errors retain diagnostics" {
    const t = std.testing;
    const chat = @import("chat.zig");
    var pool = std.heap.ArenaAllocator.init(t.allocator);
    defer pool.deinit();
    var d = chat.Decoder.init(pool.allocator(), t.allocator, .{}, .{ .id = "m", .provider = "openrouter" });
    defer d.deinit();
    d.usage.cost = .{ .total = 42, .input = 4 };
    try d.onFrame("", "{\"choices\":[],\"usage\":{\"cost\":1,\"is_byok\":false}}");
    try d.onFrame("", "{\"choices\":[],\"usage\":{\"cost\":2,\"is_byok\":false}}");
    try t.expect(d.usage.cost.?.total == 2 and d.usage.cost.?.input == 4);
    try d.onFrame("", "{\"choices\":[],\"usage\":{\"total_tokens\":9,\"cost\":3,\"is_byok\":true}}");
    try t.expect(d.usage.cost.?.total == 42 and d.usage.cost.?.input == 4);
    try t.expectError(error.ProviderError, d.onFrame("error",
        \\{"error":{"message":"timeout"},"choices":[{"finish_reason":"error","native_finish_reason":"upstream_timeout"}]}
    ));
    try t.expectEqualStrings("error.upstream_timeout", d.snapshot(.@"error").rawStopReason.?);

    var split = chat.Decoder.init(pool.allocator(), t.allocator, .{}, d.model);
    defer split.deinit();
    try split.onFrame("",
        \\{"choices":[{"finish_reason":"error","native_finish_reason":"upstream_timeout"}]}
    );
    try t.expectError(error.ProviderError, split.onFrame("", "{\"error\":{}}"));
    try t.expectEqualStrings("error.upstream_timeout", split.snapshot(.@"error").rawStopReason.?);
}
