//! Metadata only. Pi extensions/{tool-search,codemode}/tool.ts (MIT, Earendil Inc.).
const std = @import("std");
const sandbox = @import("sandbox.zig");
const wire = @import("protocol/wire.zig");
const limits = @import("limits.zig");
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
const Set = std.bit_set.StaticBitSet(limits.max.blocks);
pub const Declaration = @import("protocol/message.zig").Declaration;
pub const Mode = enum { off, on, only };
pub const Tool = struct {
    declaration: Declaration,
    exposure: enum { direct, deferred, codemode, model_only },
    namespace: Bytes = "",
    guidelines: []const Bytes = &.{},
    output_schema: ?wire.Raw = null,
    declarable: bool = true,

    fn modelOnly(self: Tool) bool {
        return self.exposure == .model_only or eq(self.declaration.name, "codemode") or eq(self.declaration.name, "tool_search");
    }
};
pub const Match = struct { name: Bytes, score: f64 };
pub const Loadout = struct {
    declared: []const Declaration,
    script: []const ScriptTool,

    pub fn beginTool(self: Loadout, pool: *sandbox.Pool, job: sandbox.Id, call: u64, name: Bytes, cancel: *sandbox.Cancel) !void {
        if (eq(name, "codemode") or eq(name, "tool_search")) return error.ModelOnlyTool;
        for (self.script) |tool| {
            if (eq(name, tool.name)) return pool.beginTool(job, call, cancel);
        }
        return error.ToolNotAvailable;
    }
};
pub const ScriptTool = struct { name: Bytes, description: Bytes, inputSchema: wire.Raw, outputSchema: wire.Raw };

fn eq(x: Bytes, y: Bytes) bool {
    return std.mem.eql(u8, x, y);
}
fn checkText(total: *usize, s: Bytes) !void {
    try limits.check(total.*, s.len, limits.max.frame);
    if (!std.unicode.utf8ValidateSlice(s)) return error.InvalidUtf8;
    total.* += s.len;
}
fn schemaAllowed(v: std.json.Value) bool {
    if (v == .array) {
        for (v.array.items) |part| if (!schemaAllowed(part)) return false;
    } else if (v == .object) {
        for (v.object.keys(), v.object.values()) |key, child| {
            if (eq(key, "properties") or eq(key, "$defs") or eq(key, "definitions") or eq(key, "patternProperties") or eq(key, "dependentSchemas") or eq(key, "dependencies")) {
                if (child != .object) return false;
                if (eq(key, "properties")) for (child.object.keys()) |name| {
                    if (name.len == 0 or name.len > 64) return false;
                    for (name) |ch| if (!std.ascii.isAlphanumeric(ch) and ch != '-' and ch != '_') return false;
                };
                for (child.object.values()) |property| {
                    if (eq(key, "dependencies") and property == .array) continue;
                    if (!schemaAllowed(property)) return false;
                }
                continue;
            }
            // Examples, enums and defaults are instance data, not nested schemas.
            for ([_]Bytes{ "items", "prefixItems", "additionalItems", "additionalProperties", "contains", "allOf", "anyOf", "oneOf", "if", "then", "else", "not", "propertyNames", "unevaluatedProperties", "unevaluatedItems", "contentSchema" }) |keyword| {
                if (eq(key, keyword) and !schemaAllowed(child)) return false;
            }
        }
    }
    return true;
}
fn makeScriptTool(a: Allocator, tool: Tool) !ScriptTool {
    const d = tool.declaration;
    var description: std.ArrayList(u8) = .empty;
    try description.appendSlice(a, d.description);
    for (tool.guidelines) |line| {
        const text = std.mem.trim(u8, line, " \t\r\n");
        if (text.len == 0) continue;
        try description.appendSlice(a, "\n- ");
        try description.appendSlice(a, text);
    }
    return .{
        .name = d.name,
        .description = description.items,
        .inputSchema = d.parameters,
        .outputSchema = tool.output_schema orelse .{ .bytes = "{\"type\":\"string\"}" },
    };
}

const separators = " \t\n\r-_.:/,;()[]{}\"";
fn frequency(text: Bytes, word: Bytes) usize {
    var words = std.mem.tokenizeAny(u8, text, separators);
    var n: usize = 0;
    while (words.next()) |w| if (std.ascii.eqlIgnoreCase(w, word)) {
        n += 1;
    };
    return n;
}
fn better(_: void, left: Match, right: Match) bool {
    if (left.score != right.score) return left.score > right.score;
    return std.mem.order(u8, left.name, right.name) == .lt;
}

/// Borrow immutable metadata for the lifetime of one owner. Search never mutates a live loadout.
pub const Catalog = struct {
    tools: []const Tool,
    active: Set = .empty,
    pending: Set = .empty,
    eligible: Set = .empty,

    pub fn init(tools: []const Tool) !Catalog {
        try limits.check(0, tools.len, limits.max.blocks);
        var self = Catalog{ .tools = tools };
        var total: usize = 0;
        for (tools, 0..) |tool, i| {
            const d = tool.declaration;
            if (d.name.len == 0 or d.name.len > 64) return error.InvalidToolName;
            for (d.name) |ch| if (!std.ascii.isAlphanumeric(ch) and ch != '-' and ch != '_') return error.InvalidToolName;
            for (tools[0..i]) |prior| if (eq(prior.declaration.name, d.name)) return error.DuplicateTool;
            try checkText(&total, d.description);
            try checkText(&total, tool.namespace);
            try limits.check(0, tool.guidelines.len, 128);
            for (tool.guidelines) |line| try checkText(&total, line);
            var pool = std.heap.ArenaAllocator.init(std.heap.c_allocator);
            defer pool.deinit();
            try checkText(&total, d.parameters.bytes);
            const input = try wire.parse(pool.allocator(), d.parameters.bytes);
            if (input != .object) return error.InvalidToolSchema;
            if (tool.output_schema) |schema| {
                try checkText(&total, schema.bytes);
                if (try wire.parse(pool.allocator(), schema.bytes) != .object) return error.InvalidToolSchema;
            }
            if (!tool.declarable or !schemaAllowed(input)) continue;
            self.eligible.set(i);
            if (tool.exposure == .direct or tool.modelOnly()) self.active.set(i);
        }
        return self;
    }
    /// BM25 saturation and document frequency over the remaining candidates.
    pub fn search(self: *Catalog, a: Allocator, query: Bytes, limit: usize) ![]const Match {
        if (limit == 0 or query.len > 1024 or !std.unicode.utf8ValidateSlice(query)) return error.InvalidSearch;
        const candidates = self.eligible.differenceWith(self.active.unionWith(self.pending));
        var scores: [limits.max.blocks]f64 = @splat(0);
        var tokens = std.mem.tokenizeAny(u8, query, separators);
        var terms: usize = 0;
        while (tokens.next()) |word| {
            terms += 1;
            if (terms > 32) return error.InvalidSearch;
            var hits: [limits.max.blocks]usize = @splat(0);
            var df: usize = 0;
            var it = candidates.iterator(.{});
            while (it.next()) |i| {
                const tool = self.tools[i];
                const d = tool.declaration;
                hits[i] = 4 * frequency(d.name, word) + 2 * frequency(tool.namespace, word) + frequency(d.description, word) + frequency(d.parameters.bytes, word);
                if (hits[i] != 0) df += 1;
            }
            const weight = @log(1.0 + (@as(f64, @floatFromInt(candidates.count() - df)) + 0.5) / (@as(f64, @floatFromInt(df)) + 0.5));
            it = candidates.iterator(.{});
            while (it.next()) |i| {
                const tf: f64 = @floatFromInt(hits[i]);
                scores[i] += weight * tf * 2.2 / (tf + 1.2);
            }
        }
        if (terms == 0) return error.InvalidSearch;
        var found: std.ArrayList(Match) = .empty;
        var it = candidates.iterator(.{});
        while (it.next()) |i| {
            const name = self.tools[i].declaration.name;
            if (std.ascii.eqlIgnoreCase(name, std.mem.trim(u8, query, " \t\n\r"))) scores[i] += 1000;
            if (scores[i] > 0) try found.append(a, .{ .name = name, .score = scores[i] });
        }
        std.mem.sort(Match, found.items, {}, better);
        const matches = found.items[0..@min(limit, found.items.len)];
        for (matches) |hit| {
            for (self.tools, 0..) |tool, i| if (eq(tool.declaration.name, hit.name)) {
                self.pending.set(i);
                break;
            };
        }
        return matches;
    }
    pub fn next(self: *Catalog, a: Allocator, mode: Mode, pool: *const sandbox.Pool) !Loadout {
        if (mode != .off and (pool.launcher == null or pool.closed or pool.capacity == 0)) return error.IsolationUnavailable;
        var direct: std.ArrayList(Declaration) = .empty;
        var script: std.ArrayList(ScriptTool) = .empty;
        var has_code = false;
        for (self.tools, 0..) |tool, i| {
            const code = eq(tool.declaration.name, "codemode");
            if (mode != .off and !tool.modelOnly()) try script.append(a, try makeScriptTool(a, tool));
            if (!self.active.isSet(i) and !self.pending.isSet(i)) continue;
            if (code and mode == .off) continue;
            if (mode == .only and tool.exposure == .direct and !tool.modelOnly()) continue;
            if (code) has_code = true;
            try direct.append(a, tool.declaration);
        }
        if (mode != .off and !has_code) return error.MissingCodeMode;
        self.active.setUnion(self.pending);
        self.pending = .empty;
        return .{ .declared = direct.items, .script = script.items };
    }
};

test "a properties key inside a default is data, not a schema" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var catalog = try Catalog.init(&.{.{ .declaration = .{
        .name = "configure",
        .description = "setup",
        .parameters = .{ .bytes =
        \\{"type":"object","properties":{"config":{"type":"object","default":{"properties":"summary"}}}}
        },
    }, .exposure = .deferred }});
    const a = arena.allocator();
    try t.expectEqual(1, (try catalog.search(a, "configure", 1)).len);
    const result = try catalog.next(a, .off, &.{ .gpa = t.allocator });
    try t.expectEqualStrings("configure", result.declared[0].name);
    try t.expect(!schemaAllowed(try wire.parse(a,
        \\{"dependencies":{"config":{"properties":{"bad name":{}}},"x":["config"]}}
    )));
}

test "rank only declarable inactive tools, apply on the next request and never expose model-only tools to scripts" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const tools = [_]Tool{
        .{ .declaration = .{ .name = "codemode", .description = "run", .parameters = .{ .bytes = "{}" } }, .exposure = .model_only },
        .{ .declaration = .{ .name = "tool_search", .description = "search", .parameters = .{ .bytes = "{}" } }, .exposure = .model_only },
        .{ .declaration = .{ .name = "read", .description = "search", .parameters = .{ .bytes = "{}" } }, .exposure = .direct },
        .{ .declaration = .{ .name = "other", .description = "search", .parameters = .{ .bytes = "{}" } }, .exposure = .deferred },
        .{ .declaration = .{ .name = "search", .description = "find", .parameters = .{ .bytes = "{}" } }, .exposure = .codemode, .guidelines = &.{"safe"} },
        .{ .declaration = .{ .name = "search_bad", .description = "search", .parameters = .{ .bytes = "{\"properties\":{\"bad name\":{}}}" } }, .exposure = .deferred },
    };
    var catalog = try Catalog.init(&tools);
    var pool = sandbox.Pool{ .gpa = t.allocator };
    defer pool.deinit() catch unreachable;
    const first = try catalog.next(a, .off, &pool);
    try t.expectEqualStrings("search", (try catalog.search(a, "search", 1))[0].name);
    try t.expectError(error.IsolationUnavailable, catalog.next(a, .only, &pool));
    try t.expectError(error.IsolationUnavailable, pool.submit("not executed", 1));
    try t.expect(first.declared.len == 2 and first.script.len == 0);
    const Stub = struct {
        fn spawn(_: *anyopaque, _: sandbox.Id, _: Bytes, _: i64) !void {
            return error.Disabled;
        }
        fn stop(_: *anyopaque, _: sandbox.Id) void {}
    };
    var ctx: u8 = 0;
    pool.launcher = .{ .ctx = &ctx, .spawn = Stub.spawn, .stop = Stub.stop };
    const next = try catalog.next(a, .only, &pool);
    var token = sandbox.Cancel{};
    try t.expectError(error.ModelOnlyTool, next.beginTool(&pool, 0, 1, "codemode", &token));
    try t.expect(next.declared.len == 3 and next.script.len == 4);
    try t.expectEqualStrings("search", next.declared[2].name);
    try t.expectEqualStrings("find\n- safe", next.script[2].description);
    const rest = try catalog.search(a, "search", 10);
    try t.expect(rest.len == 1 and eq(rest[0].name, "other"));
}
