//! Session totals use raw records once, not the context projection or cumulative events.
//! Pi coding-agent/src/core/{agent-session.ts:4451-4550,usage-totals.ts} (MIT, Earendil Inc.).
const std = @import("std");
const msg = @import("protocol/message.zig");
const wire = @import("protocol/wire.zig");
const limits = @import("limits.zig");
const os = @import("platform.zig");
const Session = @import("session.zig").Session;
const Journal = @import("store/journal.zig").Journal;
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
const Value = std.json.Value;
const Usage = msg.Usage;
const cache = @import("cache_stats.zig");

const Tokens = struct {
    input: u64,
    output: u64,
    cacheRead: u64,
    cacheWrite: u64,
    total: u64,
    reasoning: ?u64,
    imageOutput: ?u64,
    cacheWrite1h: ?u64,
    overflowed: ?bool,

    fn from(u: Usage) Tokens {
        return .{ .input = u.input, .output = u.output, .cacheRead = u.cacheRead, .cacheWrite = u.cacheWrite, .total = u.totalTokens, .reasoning = u.reasoning, .imageOutput = u.imageOutput, .cacheWrite1h = u.cacheWrite1h, .overflowed = u.overflowed };
    }
};

fn price(u: Usage) Value {
    return if (u.cost) |cost| .{ .float = cost.total } else .null;
}
fn billed(u: Usage) bool {
    return if (u.cost) |cost| cost.totalFromProvider == true else false;
}
const Totals = struct { tokens: Tokens, cost: Value, totalFromProvider: bool };
fn totals(value: ?Usage) Totals {
    const u = value orelse Usage{ .cost = .{ .total = 0 } };
    return .{ .tokens = Tokens.from(u), .cost = price(u), .totalFromProvider = billed(u) };
}

const Bucket = struct {
    key: Bytes,
    provider: ?Bytes,
    model: ?Bytes,
    cost: Value,
    totalFromProvider: bool,
    tokens: u64,
    overflowed: ?bool,

    fn before(_: void, l: Bucket, r: Bucket) bool {
        if (l.cost == .null) return false;
        return r.cost == .null or l.cost.float > r.cost.float;
    }
};
const Context = struct { contextWindow: u32, tokens: Value = .null, percent: Value = .null };

pub const Stats = struct {
    sessionFile: ?Bytes = null,
    sessionId: Bytes,
    userMessages: usize = 0,
    assistantMessages: usize = 0,
    toolCalls: usize = 0,
    toolResults: usize = 0,
    totalMessages: usize = 0,
    tokens: Tokens = undefined,
    cost: Value = .null,
    totalFromProvider: bool = false,
    costBreakdown: []const Bucket = &.{},
    cacheWarm: ?Totals = null,
    cacheWaste: ?cache.Totals = null,
    nonWarm: ?Totals = null,
    contextUsage: ?Context = null,
};

fn rowTime(row: Value) ?i64 {
    const stamp = (wire.str(row, "timestamp") catch null) orelse return null;
    return os.parseTimestamp(stamp) catch null;
}

const Group = struct { provider: ?Bytes, model: ?Bytes, tools: bool, usage: ?Usage = null };
const Builder = struct {
    a: Allocator,
    cancel: *const os.Cancel,
    stats: Stats,
    all: ?Usage = null,
    warm: ?Usage = null,
    misses: cache.Scan = .{},
    other: ?Usage = null,
    groups: std.StringHashMapUnmanaged(usize) = .empty,
    ordered: std.ArrayList(Group) = .empty,
    key_bytes: usize = 0,

    fn group(self: *Builder, provider: ?Bytes, model: ?Bytes, tools: bool) !usize {
        const p = provider orelse "";
        const m = model orelse "";
        if ((provider != null and !msg.validModel(p)) or (model != null and !msg.validModel(m))) return error.InvalidUsageModel;
        // Names can contain '/', including a model literally named Tools/summaries.
        var buf: [8193]u8 = undefined;
        const key = if (tools) "" else try std.fmt.bufPrint(&buf, "{s}\x00{s}", .{ p, m });
        if (self.groups.get(key)) |index| return index;
        try limits.check(self.ordered.items.len, 1, 1024);
        try limits.check(self.key_bytes, key.len, 1024 * 1024);
        self.key_bytes += key.len;
        const owned = try self.a.dupe(u8, key);
        const index = self.ordered.items.len;
        try self.groups.putNoClobber(self.a, owned, index);
        const item = try self.ordered.addOne(self.a);
        item.* = .{ .provider = if (provider != null) owned[0..p.len] else null, .model = if (model != null) owned[p.len + 1 ..] else null, .tools = tools };
        return index;
    }
    const Kind = enum { assistant, tools, cache_warm, other };
    fn add(self: *Builder, kind: Kind, provider: ?Bytes, model: ?Bytes, usage: Usage, timestamp: ?i64) !void {
        var u = usage;
        // The optional splits are subsets. A total-only report still carries a count.
        u.totalTokens = u.meteredTokens();
        self.all = Usage.combine(self.all, u);
        const subtotal = if (kind == .cache_warm) &self.warm else &self.other;
        subtotal.* = Usage.combine(subtotal.*, u);
        const index = try self.group(provider, model, kind == .tools);
        const item = &self.ordered.items[index];
        item.usage = Usage.combine(item.usage, u);
        if (kind == .assistant or kind == .cache_warm) {
            self.misses.observe(u, if (provider != null and model != null) index else null, timestamp, kind == .cache_warm);
        }
    }
    fn count(self: *Builder, role: msg.Role) void {
        self.stats.totalMessages += 1;
        switch (role) {
            .user => self.stats.userMessages += 1,
            .assistant => self.stats.assistantMessages += 1,
            .toolResult => self.stats.toolResults += 1,
            else => {},
        }
    }
    fn memory(self: *Builder, items: []const msg.Entry) !void {
        for (items) |item| {
            try self.cancel.check();
            const m = item.message;
            switch (item.memory) {
                .omit, .route_state, .model_change, .thinking_level_change => continue,
                .cache_warm => try self.add(.cache_warm, m.provider, m.model, m.usage orelse return error.InvalidUsage, m.timestamp),
                .keep => {
                    self.misses.reset();
                    try self.add(.tools, null, null, m.usage orelse .{}, null);
                },
                .none => {
                    self.count(m.role);
                    if (m.role == .assistant) {
                        if (m.usage == null and std.mem.eql(u8, m.api orelse "", @import("models/virtual.zig").api)) continue;
                        for (m.content) |part| {
                            if (part == .call) self.stats.toolCalls += 1;
                        }
                        try self.add(.assistant, m.provider, m.responseModel orelse m.model, m.usage orelse .{}, m.timestamp);
                    } else if (m.role == .toolResult and m.usage != null) try self.add(.tools, null, null, m.usage.?, null);
                },
            }
        }
    }
    fn disk(self: *Builder, j: *const Journal) !void {
        try j.check();
        if (j.index.damaged != 0) return error.IncompleteSessionStats;
        if (j.file != null) self.stats.sessionFile = try j.filePath(self.a);
        var remaining: usize = limits.max.history;
        for (j.index.nodes.items) |node| {
            try self.cancel.check();
            switch (node.kind) {
                .message => {
                    const role = node.role orelse return error.IncompleteSessionStats;
                    self.count(role);
                    if (role != .assistant and role != .toolResult) continue;
                },
                .usage => {},
                .compaction, .branch_summary => self.misses.reset(),
                else => continue,
            }
            try limits.check(0, node.len, remaining);
            remaining -= node.len;
            var pool = std.heap.ArenaAllocator.init(j.gpa);
            defer pool.deinit();
            const row = try node.read(pool.allocator(), j.source());
            const body = if (node.kind == .message) wire.field(row, "message") orelse return error.IncompleteSessionStats else row;
            const usage = if (wire.field(body, "usage")) |raw| try Usage.parse(raw) else null;
            if (node.kind == .usage) {
                const warm = std.mem.eql(u8, try wire.str(row, "kind") orelse "", "cache_warm");
                const stamp = if (warm) rowTime(row) else null;
                try self.add(if (warm) .cache_warm else .other, try wire.str(row, "provider"), try wire.str(row, "model"), usage orelse return error.InvalidUsage, stamp);
            } else if (node.role == .assistant) {
                if (usage == null and std.mem.eql(u8, try wire.str(body, "api") orelse "", @import("models/virtual.zig").api)) continue;
                const parts = wire.field(body, "content") orelse return error.IncompleteSessionStats;
                if (parts == .array) for (parts.array.items) |part| {
                    if (std.mem.eql(u8, try wire.str(part, "type") orelse "", "toolCall")) self.stats.toolCalls += 1;
                };
                const model = try wire.str(body, "responseModel") orelse try wire.str(body, "model");
                const stamp = wire.number(body, "timestamp") catch null;
                try self.add(.assistant, try wire.str(body, "provider"), model, usage orelse .{}, if (stamp) |v| @intCast(v) else rowTime(row));
            } else if (node.kind != .message or usage != null) {
                // An old summary without usage is unpriced, not a free model call.
                try self.add(.tools, null, null, usage orelse .{}, null);
            }
        }
        try j.check();
    }
    fn finish(self: *Builder) !Stats {
        const sum = totals(self.all);
        self.stats.tokens = sum.tokens;
        self.stats.cost = sum.cost;
        self.stats.totalFromProvider = sum.totalFromProvider;
        if (self.misses.totals.missCount != 0) self.stats.cacheWaste = self.misses.totals;
        if (self.warm != null) {
            self.stats.cacheWarm = totals(self.warm);
            self.stats.nonWarm = totals(self.other);
        }
        const buckets = try self.a.alloc(Bucket, self.ordered.items.len);
        var n: usize = 0;
        for (self.ordered.items) |item| {
            const u = item.usage.?;
            if (u.totalTokens == 0 and (u.cost == null or u.cost.?.total == 0)) continue;
            const key = if (item.tools) "Tools/summaries" else try self.a.print("{s}/{s}", .{ item.provider orelse "?", item.model orelse "?" });
            buckets[n] = .{ .key = key, .model = item.model, .provider = item.provider, .tokens = u.totalTokens, .cost = price(u), .totalFromProvider = billed(u), .overflowed = u.overflowed };
            n += 1;
        }
        std.mem.sort(Bucket, buckets[0..n], {}, Bucket.before);
        self.stats.costBreakdown = buckets[0..n];
        return self.stats;
    }
};

pub const Snapshot = struct {
    pool: std.heap.ArenaAllocator,
    data: Stats,

    pub fn init(s: *Session) !Snapshot {
        var pool = std.heap.ArenaAllocator.init(s.gpa);
        errdefer pool.deinit();
        if (@hasDecl(@import("root"), "statsStarted")) @import("root").statsStarted();
        const data = try collect(pool.allocator(), s);
        return .{ .pool = pool, .data = data };
    }
};

/// The session reservation prevents mutation until the owner joins the reader.
pub fn collect(a: Allocator, s: *Session) !Stats {
    try s.cancel.check();
    var b = Builder{ .a = a, .cancel = &s.cancel, .stats = .{ .sessionId = if (s.journal) |j| j.id else &s.memory_id } };
    if (s.journal) |j| try b.disk(j) else try b.memory(s.history.entries.items);
    if (s.model.id.len != 0 and s.compaction.contextWindow != 0) {
        const visible = try s.history.visible(a);
        const target = @import("models/virtual.zig").Binding.context(s, visible);
        const estimate = try @import("recovery.zig").contextEstimate(s, a, visible, target.model);
        var context = Context{ .contextWindow = target.policy.contextWindow };
        if (visible.len == 0 or visible[0].message.role != .compactionSummary or estimate.anchored) {
            context.tokens = .{ .integer = @intCast(estimate.tokens) };
            context.percent = .{ .float = @as(f64, @floatFromInt(estimate.tokens)) / @as(f64, @floatFromInt(context.contextWindow)) * 100 };
        }
        b.stats.contextUsage = context;
    }
    return b.finish();
}
